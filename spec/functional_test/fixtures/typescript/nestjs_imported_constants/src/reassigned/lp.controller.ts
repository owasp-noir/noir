import { Controller, Get } from '@nestjs/common';
import { LP } from './lp';

@Controller(LP)
export class ReassignedController { @Get('lp-a') a() {} }
