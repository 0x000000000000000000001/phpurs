<?php
declare(strict_types=1);

namespace Example\HelloFfi;

#[\PhpursExport('empty')]
function emptyProfile(): array
{
    return [
        'name' => 'phpurs',
        'version' => 1,
    ];
}

function formatProfile(object $profile): string
{
    return "{$profile->name} (v{$profile->version})";
}

function renameProfile(object $profile, string $name, int $version): array
{
    return [
        'name' => $name,
        'version' => $version,
    ];
}

function add(int $a, int $b): int
{
    return $a + $b;
}

function printSummary(object $initial, object $updated, int $total): void
{
    echo 'default: ' . formatProfile($initial) . PHP_EOL;
    echo 'updated: ' . formatProfile($updated) . PHP_EOL;
    echo 'sum: ' . $total . PHP_EOL;
}
