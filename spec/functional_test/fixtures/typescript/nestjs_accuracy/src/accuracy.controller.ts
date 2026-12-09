import { Body, Controller, Get, Query, UploadedFile, UploadedFiles, Post, UseInterceptors } from '@nestjs/common';
import { FileInterceptor } from '@nestjs/platform-express';
import { ApiHeader, ApiQuery } from '@nestjs/swagger';
import { ConditionalQuery, ExpressionQuery } from './decorators';
import DefaultArrowRevisionHeader from './default-arrow-decorator';
import DefaultRevisionHeader from './default-decorator';
import { HeaderField } from './fields';
import { FILE_UPLOAD_FIELD, UploadedFileInfo } from './upload.dto';
import { BatchDto } from './batch.dto';
import { SearchDto } from './search.dto';
import { UploadFiles } from './upload.dto';

@Controller('accuracy')
export class AccuracyController {
  @Get('typed-query')
  typedQuery(@Query() query: SearchDto) { return query; }

  @Get('documented-query')
  @ApiQuery({ name: 'searchBy', required: false })
  documentedQuery() { return null; }

  @Get('conditional-query')
  @ConditionalQuery({ enabled: true })
  conditionalQuery() { return null; }

  @Get('expression-query')
  @ExpressionQuery()
  expressionQuery() { return null; }

  @Get('disabled-query')
  @ConditionalQuery({ enabled: false })
  disabledQuery() { return null; }

  @Get('documented-header')
  @ApiHeader({ name: HeaderField.Revision, required: false })
  documentedHeader() { return null; }

  @Get('default-header')
  @DefaultRevisionHeader()
  defaultHeader() { return null; }

  @Get('default-arrow-header')
  @DefaultArrowRevisionHeader()
  defaultArrowHeader() { return null; }

  @Post('batch')
  batch(@Body() items: BatchDto) { return items; }

  @Post('files')
  files(@UploadedFiles() files: UploadFiles) { return files; }

  @Post('single-file')
  @UseInterceptors(FileInterceptor(FILE_UPLOAD_FIELD))
  singleFile(@UploadedFile() file: UploadedFileInfo) { return file; }

  @Post('raw-files')
  rawFiles(@UploadedFiles() files: any[]) { return files; }
}
