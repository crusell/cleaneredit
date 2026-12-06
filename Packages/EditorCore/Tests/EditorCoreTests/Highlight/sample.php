<?php
// Comment
namespace App;

use Foo\Bar;

final class Document extends Base implements Countable
{
    private const MAX = 100;
    public static int $count = 0;

    public function __construct(private string $path) {}

    public function open(): bool
    {
        $text = file_get_contents($this->path);
        echo "Read {$text} chars", 3.5, true, null;
        return $text !== false;
    }
}
?>
<p>html</p>
