<?php
declare(strict_types=1);

namespace Example\ComposerFfi;

use Amp\Future;
use League\CommonMark\CommonMarkConverter;

use function Amp\async;
use function Amp\delay;

function andThen(callable $first, callable $next): mixed
{
    return $next($first());
}

function renderMarkdown(string $markdown): string
{
    static $converter = new CommonMarkConverter([
        'html_input' => 'strip',
        'allow_unsafe_links' => false,
    ]);
    return trim((string) $converter->convert($markdown));
}

function renderConcurrently(array $docs): array
{
    $futures = [];
    foreach ($docs as $i => $doc) {
        $futures[] = async(static function () use ($doc, $i): array {
            delay(0.005 * ($i + 1));
            return [
                'title' => $doc->title,
                'html' => renderMarkdown($doc->markdown),
            ];
        });
    }
    return Future\await($futures);
}

function printSummary(string $heading, array $rendered): void
{
    echo $heading . PHP_EOL;
    foreach ($rendered as $item) {
        echo "[{$item->title}] {$item->html}" . PHP_EOL;
    }
}
