<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

// `name:` after an `aliases:` array.
#[AsCommand(aliases: ['app:sync-all'], name: 'app:sync')]
class SyncCommand extends Command
{
    protected function configure(): void
    {
        $this->addOption('dry-run');
    }
}
