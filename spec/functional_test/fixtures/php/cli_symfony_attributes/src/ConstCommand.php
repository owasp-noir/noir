<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

// `name:` is a constant. The description is not the command name.
#[AsCommand(
    description: 'Import entries',
    name: self::NAME,
)]
class ConstCommand extends Command
{
    public const NAME = 'app:const';
}

// Nor is an alias, when `name:` is not a string literal.
#[AsCommand(name: self::NAME, aliases: ['app:imp'])]
class AliasConstCommand extends Command
{
    public const NAME = 'app:const-alias';
}
