<?php
declare(strict_types=1);

function addInt(int $a, int $b): int
{
    return $a + $b;
}

function subInt(int $a, int $b): int
{
    return $a - $b;
}

function printReport(string $greeting, int $fib35): void
{
    echo $greeting . PHP_EOL;
    echo "fib(35) = {$fib35}" . PHP_EOL;
}
