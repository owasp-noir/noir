import { applyDecorators } from '@nestjs/common';
import { ApiHeader, ApiQuery } from '@nestjs/swagger';
import { QueryField } from './fields';

export const ConditionalQuery = (options: { enabled?: boolean } = {}) => {
  const decorators: MethodDecorator[] = [];
  const unused = () => ApiHeader({ name: 'x-unused' });
  const ignoredDecorators: MethodDecorator[] = [];
  ignoredDecorators.push(ApiHeader({ name: 'x-unused-push' }));
  if (options.enabled) {
    decorators.push(ApiQuery({ name: QueryField.Search }));
  } else {
    decorators.push(ApiHeader({ name: 'x-revision' }));
  }
  void unused;
  void ignoredDecorators;
  return applyDecorators(...decorators);
};

export const ExpressionQuery = () => applyDecorators(ApiQuery({ name: 'searchBy' }));
