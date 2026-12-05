<?php

namespace App\Api;

class Paths
{
    // const PREFIX = 'commented';
    const PREFIX = 'v2';
    const NESTED = self::PREFIX . '/n';
    final public const string TYPED = 'typed';
    const PATH = 'const-path', OTHER_PATH = 'other-path';
    // Computed at runtime: never read as a prefix.
    const COMPUTED = PHP_VERSION;

    public static function prefix(): string
    {
        switch (self::PREFIX) {
            case 'v2':
                return 'method';
        }
        return '';
    }
}
