import { applyDecorators } from '@nestjs/common';
import { ApiHeader } from '@nestjs/swagger';

export default () => applyDecorators(ApiHeader({ name: 'x-arrow-revision' }));
