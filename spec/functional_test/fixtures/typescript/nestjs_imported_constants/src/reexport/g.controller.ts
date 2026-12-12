import { Controller, Get } from '@nestjs/common';
import { X } from './barrel';

@Controller(X)
export class ReexportController { @Get('g') g() {} }
