import { z as schema } from 'zod';
import { createZodDto } from 'nestjs-zod';

const Base = schema.object({ name: schema.string(), secret: schema.string() });
const Extra = schema.object({ active: schema.boolean() });
const mask = { name: true, secret: false } as const;

export class CreateInput extends createZodDto(Base.pick(mask).safeExtend(Extra.shape)) {}
