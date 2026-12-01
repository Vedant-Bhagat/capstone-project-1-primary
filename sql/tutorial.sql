-- tutorial.sql -- vector search in MariaDB, from nothing, in one file.
--
--     mariadb -u root -t < sql/tutorial.sql
--     PowerShell:  Get-Content sql/tutorial.sql | mariadb -u root -t
--
-- Needs MariaDB 11.8 or later. No Python, no corpus, no embedding model. It
-- uses only its own database, `vector_tutorial`, which it recreates on each
-- run and leaves in place afterwards. It never touches `wikirag`. It
-- finishes in well under a second.
--
-- Read it top to bottom next to its output. Every step says what you should
-- see; if your output differs, that difference is worth knowing about.

DROP DATABASE IF EXISTS vector_tutorial;
CREATE DATABASE vector_tutorial;
USE vector_tutorial;

-- ---------------------------------------------------------------------------
-- STEP 1. A table with a VECTOR column, and a VECTOR INDEX.
--
-- Real embeddings have hundreds of dimensions and no human meaning. These have
-- three, and each one means something, so you can predict every answer below
-- before you run it:
--
--     [ animal, vehicle, food ]
--
-- "Wolves" is [10, 0, 0]: all animal. "Horse-drawn carts" is [6, 6, 0]: half
-- animal, half vehicle. A query for "animals" is the vector [1, 0, 0].
--
-- Two tables, as in a real application: `articles` holds ordinary relational
-- data, `chunks` holds one embedding per piece of text and points back to its
-- article. (Real articles have many chunks; one each keeps this readable.)
-- ---------------------------------------------------------------------------

CREATE TABLE articles (
  id    INT PRIMARY KEY,
  title VARCHAR(100) NOT NULL,
  year  SMALLINT NOT NULL
);

CREATE TABLE chunks (
  id         INT PRIMARY KEY,
  article_id INT NOT NULL,
  lang       CHAR(2) NOT NULL,
  v          VECTOR(3) NOT NULL,        -- 3 floats; an indexed vector must be NOT NULL
  KEY ix_lang (lang)
);

INSERT INTO articles VALUES
  (1, 'Wolves',            2024),
  (2, 'Dogs',              2019),
  (3, 'Cats',              2023),
  (4, 'Horse-drawn carts', 2020),
  (5, 'Cheese',            2023),
  (6, 'Bread',             2022),
  (7, 'Bicycles',          2021),
  (8, 'Trains',            2024);

-- VEC_FromText turns a JSON-style array into the binary VECTOR value.
INSERT INTO chunks VALUES
  (1, 1, 'en', VEC_FromText('[10, 0, 0]')),
  (2, 2, 'en', VEC_FromText('[ 9, 0, 1]')),
  (3, 3, 'fr', VEC_FromText('[ 8, 0, 2]')),
  (4, 4, 'en', VEC_FromText('[ 6, 6, 0]')),
  (5, 5, 'en', VEC_FromText('[ 1, 0, 9]')),
  (6, 6, 'en', VEC_FromText('[ 0, 0,10]')),
  (7, 7, 'en', VEC_FromText('[ 0,10, 0]')),
  (8, 8, 'en', VEC_FromText('[ 0, 9, 1]'));

-- The index is added after the rows are in, which is also how you would load a
-- real corpus (building the graph once is faster than growing it row by row).
-- Only one VECTOR INDEX is allowed per table. Its options are fixed when it is
-- built: DISTANCE must match the function you search with (step 2), and M is
-- explained in step 5.
ALTER TABLE chunks ADD VECTOR INDEX (v) M=16 DISTANCE=cosine;

-- You should see the index listed with M=16 and cosine distance. The exact
-- text varies by version; on 13.0.2 this showed:
--     VECTOR KEY `v` (`v`) `M`='16' `DISTANCE`='cosine'
SHOW CREATE TABLE chunks\G

-- ---------------------------------------------------------------------------
-- STEP 2. Nearest neighbours: "which chunks are most about animals?"
--
-- Cosine distance measures the ANGLE between two vectors, not their length:
-- 0 means same direction, 1 means at right angles. [10,0,0] and [1,0,0] point
-- the same way, so their distance is 0 even though one is ten times longer.
--
-- You should see, in this order, without needing a calculator:
--     Wolves             0.0000   pure animal
--     Dogs               0.0061   almost pure animal
--     Cats               0.0299   a little less
--
-- In the full ranking after it, three rows tie at exactly 1: Bread, Bicycles
-- and Trains. Because cosine distance ignores length, [0,0,10], [0,10,0] and
-- [0,9,1] count the same: none has any animal component, so each is at right
-- angles to [1,0,0]. That query breaks the tie by title, so the three always
-- come out in the same order.
-- ---------------------------------------------------------------------------

SET @animals = VEC_FromText('[1, 0, 0]');

SELECT c.id, a.title,
       ROUND(VEC_DISTANCE_COSINE(c.v, @animals), 4) AS distance
FROM chunks c JOIN articles a ON a.id = c.article_id
ORDER BY VEC_DISTANCE_COSINE(c.v, @animals)
LIMIT 3;

-- The whole ranking, so you can check the order by eye:
SELECT a.title, VEC_ToText(c.v) AS vec,
       ROUND(VEC_DISTANCE_COSINE(c.v, @animals), 4) AS distance
FROM chunks c JOIN articles a ON a.id = c.article_id
ORDER BY distance, a.title;

-- ---------------------------------------------------------------------------
-- STEP 3. The hybrid query: semantic search AND ordinary SQL, one statement.
--
-- "The three English chunks most about animals, from articles since 2022."
-- The vector ranks; the WHERE filters on two ordinary columns, one of them in
-- another table reached by a JOIN.
--
-- You should see:
--     Wolves   0.0000        (en, 2024)
--     Cheese   0.8896        (en, 2023) -- the best of what is left
--     Bread    1.0000        (en, 2022)
-- Dogs (2019), Carts (2020) and Bicycles (2021) are too old, and Cats is in
-- French. Trains (en, 2024) passes the filter too, but it ties with Bread at
-- exactly 1. The second sort key, a.title, breaks that tie, so every server
-- returns Bread and not Trains. Without it, the server is free to return
-- either one. Cheese is a poor match, and SQL returns it anyway: LIMIT 3 means
-- "the best three that pass the filter", not "only good matches". To drop poor
-- matches as well, add a threshold, e.g. HAVING distance < 0.5.
-- ---------------------------------------------------------------------------

SELECT a.title, c.lang, a.year,
       ROUND(VEC_DISTANCE_COSINE(c.v, @animals), 4) AS distance
FROM chunks c FORCE INDEX (ix_lang)
JOIN articles a ON a.id = c.article_id
WHERE c.lang = 'en' AND a.year >= 2022
ORDER BY VEC_DISTANCE_COSINE(c.v, @animals), a.title
LIMIT 3;

-- ---------------------------------------------------------------------------
-- STEP 4. EXPLAIN: which index does each query use?
--
-- The `key` column is the one to read.
--
-- (a) Plain nearest-neighbour search. You should see key = v: the HNSW graph
--     is walked instead of measuring the distance to every row. The optimizer
--     only does this for ORDER BY <the distance function> ... LIMIT n, and
--     only when the function matches the index's DISTANCE (cosine here). Swap
--     in VEC_DISTANCE_EUCLIDEAN and key goes back to NULL: a full scan.
-- ---------------------------------------------------------------------------

EXPLAIN SELECT id FROM chunks
ORDER BY VEC_DISTANCE_COSINE(v, @animals) LIMIT 3;

EXPLAIN SELECT id FROM chunks
ORDER BY VEC_DISTANCE_EUCLIDEAN(v, @animals) LIMIT 3;

-- (b) The same search with a filter, with and without FORCE INDEX.
--
--     Unhinted, the optimizer decides on cost whether to walk the graph and
--     filter what it finds, or to filter first and measure distance only for
--     the rows that pass. The choice can differ by version and data size.
--     On 13.0.2 this showed key = v, Using where: even on 8 rows it walked
--     the graph and filtered afterwards. Your server may choose ix_lang.
--
--     With FORCE INDEX (ix_lang) it filters first with the ordinary b-tree,
--     then computes the exact distance for each row that passed. The answer
--     is always exact, at the price of measuring every matching row.
--
--     Why this matters: when the graph is walked first, the server can stop
--     having found FEWER rows than LIMIT asked for, with no error. On 8 rows
--     you will not see it. On 2,048 rows you will: sql/retrieval/
--     minimal_repro.sql reports how many of its 8 categories came back
--     with fewer than the 10 rows requested, and the worst count among them.
--     That is why every hybrid query in this repository forces the b-tree,
--     and why step 3 does too.
-- ---------------------------------------------------------------------------

EXPLAIN SELECT id FROM chunks
WHERE lang = 'en'
ORDER BY VEC_DISTANCE_COSINE(v, @animals) LIMIT 3;

EXPLAIN SELECT id FROM chunks FORCE INDEX (ix_lang)
WHERE lang = 'en'
ORDER BY VEC_DISTANCE_COSINE(v, @animals) LIMIT 3;

-- ---------------------------------------------------------------------------
-- STEP 5. M: the one index setting worth changing.
--
-- The VECTOR INDEX is an HNSW graph. M is how many neighbours each node keeps
-- links to: more links, more routes to the true nearest rows, so better
-- recall, at the cost of a bigger index and a slower build. It is fixed per
-- index when the index is built. A query cannot change it, and changing it
-- later means DROP INDEX and ADD VECTOR INDEX again.
--
-- If you leave M out, the index takes the server's mhnsw_default_m, which is 6
-- (you should see 6 below unless your server is configured otherwise). On 8
-- rows any M finds everything. On our real corpus (18,651 chunks, 384 dims)
-- it does not -- docs/findings.md, recall@10 at the default ef_search of 20:
--
--     M = 6  (the default)  0.8333 -- one right answer in six lost, and no
--                                     ef_search up to 1000 gets it to 0.98
--     M = 16                0.9944 -- for 0.1 ms more per query and 19 s
--                                     more one-off build
--
-- So set M explicitly, as step 1 did, rather than inherit the default.
-- mhnsw_ef_search is the other dial: it widens each search at query time and
-- can be set per session, but it cannot make up for a graph that is too sparse.
-- ---------------------------------------------------------------------------

SELECT @@mhnsw_default_m AS default_m, @@mhnsw_ef_search AS ef_search;

-- Rebuilding with a different M -- the only way to change it:
ALTER TABLE chunks DROP INDEX v;
ALTER TABLE chunks ADD VECTOR INDEX (v) M=32 DISTANCE=cosine;

-- You should see the same three rows as step 2: on 8 rows, M changes nothing.
SELECT c.id, a.title,
       ROUND(VEC_DISTANCE_COSINE(c.v, @animals), 4) AS distance
FROM chunks c JOIN articles a ON a.id = c.article_id
ORDER BY VEC_DISTANCE_COSINE(c.v, @animals)
LIMIT 3;

-- ---------------------------------------------------------------------------
-- STEP 6. What this gives you that a separate vector store would not.
--
--   * One query. Step 3 ranked by meaning, filtered on a column, and joined a
--     second table in one statement. With a separate store that is two
--     systems, two round trips, and your code stitching IDs together.
--   * One copy of the truth. The vector sits in the same row, under the same
--     transactions, backups and permissions as the data it describes, so
--     there is no sync job and no window where the rows disagree. That is
--     true for the data. The vector INDEX is another matter: after a
--     foreign-key ON DELETE CASCADE it can drift from the rows and miss some
--     of them (https://jira.mariadb.org/browse/MDEV-41227). The ticket
--     reports it for cosine indexes, and this tutorial's index is
--     DISTANCE=cosine, so the caveat applies here. Deleting the child rows
--     directly, before the parent, does not trigger it.
--   * The planner is visible. EXPLAIN and FORCE INDEX (step 4) let you see
--     and control the plan, which is how this repo found and worked around
--     the under-return above.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- The database is left in place on purpose, like minimal_repro.sql and
-- cascade_repro.sql, so you can keep exploring: USE vector_tutorial; and try
-- your own query vectors. Running this file again is clean, because it starts
-- with DROP DATABASE IF EXISTS vector_tutorial. When you are done:
--     DROP DATABASE vector_tutorial;
-- ---------------------------------------------------------------------------

SELECT 'tutorial.sql finished; vector_tutorial left in place to explore' AS result;
