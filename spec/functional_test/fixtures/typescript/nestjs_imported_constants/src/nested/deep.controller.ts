import { Controller, Get } from '@nestjs/common';
import { DEEP } from '../shared/deep';

@Controller(DEEP)
export class DeepController { @Get('x') x() {} }
