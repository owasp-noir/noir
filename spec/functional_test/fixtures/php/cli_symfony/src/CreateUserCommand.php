<?php

namespace App\Command;

use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputArgument;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;

class CreateUserCommand extends Command
{
    protected function configure(): void
    {
        $this->setName('app:create-user')
            ->addArgument('username', InputArgument::REQUIRED)->addArgument('team', InputArgument::OPTIONAL)
            ->addOption('admin', null, InputOption::VALUE_NONE)->addOption('dry-run', null, InputOption::VALUE_NONE);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $token = getenv('API_TOKEN');
        global $argv;
        $first = $argv[1] ?? null; $second = $argv[2] ?? null;

        return 0;
    }
}
