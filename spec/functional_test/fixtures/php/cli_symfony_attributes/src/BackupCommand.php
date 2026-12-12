<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

// Positional name and description.
#[AsCommand('app:backup', 'Back up the database')]
class BackupCommand extends Command
{
    protected function configure(): void
    {
        $this->addArgument('target');
    }
}
