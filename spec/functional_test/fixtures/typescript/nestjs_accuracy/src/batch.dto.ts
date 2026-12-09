import { createZodDto } from 'nestjs-zod';
import { z } from 'zod';
import { PayloadField } from './fields';

const BatchSchema = z.array(
  z.object({
    [PayloadField.Name]: z.string(),
    itemId: z.string(),
  }),
);

export class BatchDto extends createZodDto(BatchSchema) {}
