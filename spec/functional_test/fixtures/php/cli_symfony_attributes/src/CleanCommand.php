<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

// `name|alias`: the command is app:clean.
#[AsCommand('app:clean|app:c', 'Clean up')]
class CleanCommand extends Command
{
}
