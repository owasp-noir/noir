<?php

namespace Config;

use CodeIgniter\Config\BaseConfig;

class Partner extends BaseConfig
{
    public const ROOT   = 'partner';
    public const PREFIX = self::ROOT . '/v6';

    public string $prefix = 'runtime';
}
