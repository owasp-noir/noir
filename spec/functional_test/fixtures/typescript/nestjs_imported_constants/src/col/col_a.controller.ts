import { Controller, Get } from '@nestjs/common';
import { PATH } from './a';

@Controller(PATH)
export class ColAController { @Get('who') who() {} }
