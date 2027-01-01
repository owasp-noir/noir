import { NestFactory } from '@nestjs/core';
import { StockModule } from './stock.module';

async function bootstrap() {
  const app = await NestFactory.create(StockModule);
  app.setGlobalPrefix('stock', { exclude: ['bins/*', 'rows/*/end', 'feeds/{*path}', 'items/:sku'] });
  await app.listen(3001);
}
bootstrap();
