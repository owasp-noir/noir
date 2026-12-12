import { NestFactory } from '@nestjs/core';
import { AppModule } from './app.module';
import { API_PREFIX } from './paths';

async function bootstrap() {
  const app = await NestFactory.create(AppModule);
  // The global prefix is an imported constant too.
  app.setGlobalPrefix(API_PREFIX);
  await app.listen(3000);
}
bootstrap();
