function listUsers(query) {
  return [query]
}

const users = (request, response) => {
  response.json(listUsers(request.query.search))
}
export default users
