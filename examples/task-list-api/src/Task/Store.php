<?php
declare(strict_types=1);

namespace TaskListApi\Store;

use PDO;

function openStore(string $dbPath): PDO {
    $pdo = new PDO('sqlite:' . $dbPath, null, null, [
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
    ]);
    $pdo->exec('PRAGMA journal_mode = WAL');
    $pdo->exec(
        'CREATE TABLE IF NOT EXISTS tasks (' .
        '  id INTEGER PRIMARY KEY AUTOINCREMENT,' .
        '  title TEXT NOT NULL,' .
        '  done INTEGER NOT NULL DEFAULT 0' .
        ')'
    );
    return $pdo;
}

function closeStore(PDO $pdo): void {
    // Release the SQLite connection explicitly before process exit.
    $pdo->exec('PRAGMA optimize');
}

function rowToTask(array $row): array {
    return [
        'id' => (int) $row['id'],
        'title' => (string) $row['title'],
        'done' => ((int) $row['done']) !== 0,
    ];
}

function listTasks(PDO $pdo): array {
    $rows = $pdo->query('SELECT id, title, done FROM tasks ORDER BY id ASC')->fetchAll();
    $out = [];
    foreach ($rows as $row) {
        $out[] = rowToTask($row);
    }
    return $out;
}

function createTask(PDO $pdo, string $title): array {
    $stmt = $pdo->prepare('INSERT INTO tasks (title, done) VALUES (:title, 0)');
    $stmt->execute([':title' => $title]);
    $id = (int) $pdo->lastInsertId();
    return ['id' => $id, 'title' => $title, 'done' => false];
}

function markTaskDoneImpl(PDO $pdo, int $id, callable $just, mixed $nothing): mixed {
    $stmt = $pdo->prepare('UPDATE tasks SET done = 1 WHERE id = :id');
    $stmt->execute([':id' => $id]);
    $sel = $pdo->prepare('SELECT id, title, done FROM tasks WHERE id = :id');
    $sel->execute([':id' => $id]);
    $row = $sel->fetch();
    if (!\is_array($row)) {
        return $nothing;
    }
    // \phpurs_record is provided by the generated phpurs shared runtime.
    return $just(\phpurs_record(rowToTask($row)));
}

function deleteTask(PDO $pdo, int $id): bool {
    $stmt = $pdo->prepare('DELETE FROM tasks WHERE id = :id');
    $stmt->execute([':id' => $id]);
    return $stmt->rowCount() > 0;
}
