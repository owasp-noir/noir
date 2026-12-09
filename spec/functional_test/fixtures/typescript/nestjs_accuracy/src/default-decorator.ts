import { applyDecorators } from '@nestjs/common';
import { ApiHeader } from '@nestjs/swagger';

export default function DefaultRevisionHeader() {
  return applyDecorators(ApiHeader({ name: 'x-default-revision' }));
}
