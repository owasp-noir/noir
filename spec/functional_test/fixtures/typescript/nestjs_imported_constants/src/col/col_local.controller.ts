import { Controller, Get } from '@nestjs/common';

// Same name as the export of ./a and ./b, declared here instead.
const PATH = 'col-local';

@Controller(PATH)
export class ColLocalController { @Get('who') who() {} }
