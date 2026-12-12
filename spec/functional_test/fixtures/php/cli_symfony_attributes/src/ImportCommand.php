<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

#[AsCommand(
    description: 'Import entries',
    name: 'app:import',
)]
class ImportCommand extends Command
{
}
