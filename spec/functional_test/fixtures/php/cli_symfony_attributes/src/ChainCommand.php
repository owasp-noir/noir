<?php

namespace App\Command;

use Symfony\Component\Console\Command\Command;

class ChainCommand extends Command
{
    protected function configure(): void
    {
        $this
            ->setDescription('Fetch a URL')
            ->setName('app:chain')
            ->addArgument('target');
    }
}

class HeadedChainCommand extends Command
{
    protected function configure(): void
    {
        $this->setDescription('Sync')
            ->setName('app:headed')
            ->addOption('force');
    }
}
