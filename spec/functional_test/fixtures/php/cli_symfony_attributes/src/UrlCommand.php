<?php

namespace App\Command;

use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Output\OutputInterface;

class UrlCommand extends Command
{
    protected function configure(): void
    {
        $this
            ->setName('app:url')
            ->addArgument('url');
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $entry = new Entry();
        // An entity's setName is not a command.
        $entry
            ->setName('not-a-command');

        return Command::SUCCESS;
    }
}
