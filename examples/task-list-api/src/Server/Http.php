<?php
declare(strict_types=1);

namespace TaskListApi\Http;

function readConfig(mixed $_unit): array {
    $host = \getenv('HOST');
    $portRaw = \getenv('PORT');
    $dbPath = \getenv('DB_PATH');
    return [
        'host' => ($host !== false && $host !== '') ? $host : '127.0.0.1',
        'port' => ($portRaw !== false && \is_numeric($portRaw)) ? (int) $portRaw : 8080,
        'dbPath' => ($dbPath !== false && $dbPath !== '') ? $dbPath : 'tasks.db',
    ];
}

function statusText(int $code): string {
    return match ($code) {
        200 => 'OK',
        201 => 'Created',
        204 => 'No Content',
        400 => 'Bad Request',
        404 => 'Not Found',
        405 => 'Method Not Allowed',
        default => 'Internal Server Error',
    };
}

function readHttpRequest($conn): ?array {
    \stream_set_blocking($conn, true);
    \stream_set_timeout($conn, 2);
    $raw = '';
    while (\strpos($raw, "\r\n\r\n") === false) {
        $chunk = \fread($conn, 4096);
        if ($chunk === false || $chunk === '') {
            break;
        }
        $raw .= $chunk;
        if (\strlen($raw) > 1048576) {
            return null;
        }
    }
    $sep = \strpos($raw, "\r\n\r\n");
    if ($sep === false) {
        return null;
    }
    $headerPart = \substr($raw, 0, $sep);
    $body = \substr($raw, $sep + 4);
    $lines = \explode("\r\n", $headerPart);
    $reqLine = \explode(' ', $lines[0] ?? '', 3);
    if (\count($reqLine) < 2) {
        return null;
    }
    $contentLength = 0;
    for ($i = 1, $n = \count($lines); $i < $n; $i++) {
        $parts = \explode(':', $lines[$i], 2);
        if (\count($parts) === 2 && \strtolower(\trim($parts[0])) === 'content-length') {
            $contentLength = \max(0, (int) \trim($parts[1]));
        }
    }
    while (\strlen($body) < $contentLength) {
        $need = $contentLength - \strlen($body);
        $chunk = \fread($conn, \min(8192, $need));
        if ($chunk === false || $chunk === '') {
            break;
        }
        $body .= $chunk;
    }
    return [
        'method' => \strtoupper($reqLine[0]),
        'path' => $reqLine[1],
        'body' => \substr($body, 0, $contentLength),
    ];
}

function serve(string $host, int $port, callable $handler, callable $onStop): void {
    $server = @\stream_socket_server("tcp://{$host}:{$port}", $errno, $errstr);
    if ($server === false) {
        throw new \RuntimeException("Failed to listen on {$host}:{$port}: {$errstr} ({$errno})");
    }
    \stream_set_blocking($server, false);
    $bound = \stream_socket_get_name($server, false);
    echo "LISTENING http://{$bound}\n";
    \flush();

    $running = true;
    if (\function_exists('pcntl_async_signals') && \function_exists('pcntl_signal')) {
        \pcntl_async_signals(true);
        $stop = static function () use (&$running): void {
            $running = false;
        };
        \pcntl_signal(\SIGINT, $stop);
        \pcntl_signal(\SIGTERM, $stop);
    }

    try {
        while ($running) {
            $read = [$server];
            $write = null;
            $except = null;
            $ready = @\stream_select($read, $write, $except, 0, 100000);
            if ($ready === false || $ready === 0) {
                continue;
            }
            $conn = @\stream_socket_accept($server, 0);
            if ($conn === false) {
                continue;
            }
            try {
                $req = readHttpRequest($conn);
                if ($req !== null) {
                    // Provided by the generated phpurs shared runtime.
                    $resp = $handler(\phpurs_record($req));
                    $status = (int) $resp->status;
                    $contentType = (string) $resp->contentType;
                    $body = (string) $resp->body;
                    $len = \strlen($body);
                    $reason = statusText($status);
                    $wire = "HTTP/1.1 {$status} {$reason}\r\n"
                        . "Content-Type: {$contentType}\r\n"
                        . "Content-Length: {$len}\r\n"
                        . "Connection: close\r\n\r\n"
                        . $body;
                    \fwrite($conn, $wire);
                }
            } finally {
                \fclose($conn);
            }
        }
    } finally {
        \fclose($server);
        $onStop(null);
        echo "STOPPED\n";
        \flush();
    }
}
