import { Controller, Get, Module } from '@nestjs/common';

@Controller('called')
export class CalledController {
  @Get('ping') read() {}
}
@Module({ controllers: [CalledController] })
export class CalledModule {}

@Controller('spread')
export class SpreadController {
  @Get('ping') read() {}
}
@Module({ controllers: [SpreadController] })
export class SpreadModule {}

@Controller('mapped')
export class MappedController {
  @Get('ping') read() {}
}
@Module({ controllers: [MappedController] })
export class MappedModule {}

@Controller('pushed')
export class PushedController {
  @Get('ping') read() {}
}
@Module({ controllers: [PushedController] })
export class PushedModule {}

@Controller('third')
export class ThirdController {
  @Get('ping') read() {}
}
@Module({ controllers: [ThirdController] })
export class ThirdModule {}

@Controller('kid')
export class KidController {
  @Get('ping') read() {}
}
@Module({ controllers: [KidController] })
export class KidModule {}

@Controller('alone')
export class AloneController {
  @Get('ping') read() {}
}
@Module({ controllers: [AloneController] })
export class AloneModule {}

@Controller('parent')
export class ParentController {
  @Get('ping') read() {}
}
@Module({ controllers: [ParentController] })
export class ParentModule {}
