<?php

namespace App\Command;

use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;

// A leading `|` hides the command; its name is app:secret.
#[AsCommand('|app:secret')]
class SecretCommand extends Command
{
}
