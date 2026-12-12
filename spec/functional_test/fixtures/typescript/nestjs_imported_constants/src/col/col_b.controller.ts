import { Controller, Get } from '@nestjs/common';
import { PATH } from './b';

@Controller(PATH)
export class ColBController { @Get('who') who() {} }
