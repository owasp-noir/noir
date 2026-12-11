import { Body, Controller, Delete, Get, Param, Post } from '@nestjs/common';
import { routesV1 } from '../configs/app.routes';

@Controller(routesV1.version)
export class UsersController {
  @Get(routesV1.user.root)
  findUsers() {
    return [];
  }

  @Post(routesV1.user.root)
  createUser(@Body() body: unknown) {
    return body;
  }

  @Delete(routesV1.user.delete)
  deleteUser(@Param('id') id: string) {
    return id;
  }
}
