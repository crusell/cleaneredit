-- Comment
CREATE TABLE documents (
    id INTEGER PRIMARY KEY,
    name VARCHAR(255) NOT NULL,
    size BIGINT DEFAULT 0
);

SELECT d.name, COUNT(*) AS n
FROM documents d
WHERE d.size > 1024 AND d.name LIKE 'a%'
GROUP BY d.name
ORDER BY n DESC;
