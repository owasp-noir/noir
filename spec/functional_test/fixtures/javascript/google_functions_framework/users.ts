import { http as serve, cloudEvent } from '@google-cloud/functions-framework'
const target = 'createUser' as const
function create(request: Request, response: Response) {
  return response.send(save(request.body.email, request.cookies.session))
}
serve(target, create)
cloudEvent('onMessage', create)
