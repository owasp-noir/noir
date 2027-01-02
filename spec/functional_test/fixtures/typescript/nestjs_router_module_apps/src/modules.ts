import { Controller, Get, Module } from '@nestjs/common';

@Controller('shared')
export class SharedController {
  @Get('ping') read() {}
}
@Module({ controllers: [SharedController] })
export class SharedModule {}

@Controller('inline')
export class InlineController {
  @Get('ping') read() {}
}
@Module({ controllers: [InlineController] })
export class InlineModule {}

@Controller('mounted')
export class MountedController {
  @Get('ping') read() {}
}
@Module({ controllers: [MountedController] })
export class MountedModule {}

@Controller('shadow')
export class ShadowController {
  @Get('ping') read() {}
}
@Module({ controllers: [ShadowController] })
export class ShadowModule {}

@Controller('grouped')
export class GroupedController {
  @Get('ping') read() {}
}
@Module({ controllers: [GroupedController] })
export class GroupedModule {}

@Controller('listed')
export class ListedController {
  @Get('ping') read() {}
}
@Module({ controllers: [ListedController] })
export class ListedModule {}

@Controller('job')
export class JobController {
  @Get('ping') read() {}
}
@Module({ controllers: [JobController] })
export class JobModule {}
