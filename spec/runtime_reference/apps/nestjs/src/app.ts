import { Controller, Get, Head, Module, Param, Patch, Post } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';

@Controller('books')
class BooksController {
  @Get()
  list() {
    return [];
  }

  @Get(':id')
  read(@Param('id') id: string) {
    return { id };
  }

  @Patch(':id')
  update(@Param('id') id: string) {
    return { id };
  }

  @Head(':id/reservations')
  reservations() {}

  @Post(':id/reservations')
  reserve(@Param('id') id: string) {
    return { id };
  }
}

@Module({ controllers: [BooksController] })
class CatalogModule {}

export async function createApp() {
  const app = await NestFactory.create(CatalogModule, { logger: false });
  app.setGlobalPrefix('api/catalog');
  return app;
}
