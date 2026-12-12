import { Controller, Get } from '@nestjs/common';
import { PETS_PATH } from './paths';

@Controller(PETS_PATH)
export class PetsController {
  @Get()
  list() {
    return 'pets';
  }
}
