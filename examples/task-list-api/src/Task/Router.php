<?php
declare(strict_types=1);

namespace TaskListApi\Router;

function eqStr(string $a, string $b): bool {
    return $a === $b;
}

function parseTaskPath(string $path, callable $justInt, mixed $noInt): array {
    $clean = \explode('?', $path, 2)[0];
    if (\preg_match('#^/tasks/(\d+)/done$#', $clean, $m) === 1) {
        return ['kind' => 'done', 'id' => $justInt((int) $m[1])];
    }
    if (\preg_match('#^/tasks/(\d+)$#', $clean, $m) === 1) {
        return ['kind' => 'item', 'id' => $justInt((int) $m[1])];
    }
    return ['kind' => 'none', 'id' => $noInt];
}

function parseCreateTitle(string $body): array {
    $decoded = \json_decode($body, true);
    if (!\is_array($decoded)) {
        return ['ok' => false, 'title' => '', 'error' => 'invalid JSON body'];
    }
    $raw = $decoded['title'] ?? null;
    if (!\is_string($raw)) {
        return ['ok' => false, 'title' => '', 'error' => 'title must be a string'];
    }
    $title = \trim($raw);
    if ($title === '') {
        return ['ok' => false, 'title' => '', 'error' => 'title must not be empty'];
    }
    return ['ok' => true, 'title' => $title, 'error' => ''];
}

function encodeTaskJson(object $task): string {
    return \json_encode([
        'id' => (int) $task->id,
        'title' => (string) $task->title,
        'done' => (bool) $task->done,
    ], \JSON_THROW_ON_ERROR);
}

function encodeTasksJson(array $tasks): string {
    $items = [];
    foreach ($tasks as $task) {
        $items[] = [
            'id' => (int) $task->id,
            'title' => (string) $task->title,
            'done' => (bool) $task->done,
        ];
    }
    return \json_encode(['tasks' => $items], \JSON_THROW_ON_ERROR);
}

function encodeErrorJson(string $message): string {
    return \json_encode(['error' => $message], \JSON_THROW_ON_ERROR);
}
