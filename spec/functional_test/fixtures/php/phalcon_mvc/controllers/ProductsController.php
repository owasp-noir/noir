<?php
use Phalcon\Mvc\Controller;

/**
 * @RoutePrefix('/api/products')
 */
class ProductsController extends Controller
{
    private const EXAMPLE = <<<'DOC'
    /** @Route('/example', 'GET') */
    /** @Get('/other-example') */
    DOC;

    /**
     * @Get('/search')
     */
    public function searchAction()
    {
        $q = $this->request->getQuery('q');
    }

    /**
     * @Route('/save', methods={'POST', 'PUT'})
     */
    public function saveAction()
    {
        $name = $this->request->getPost('name');
    }
}
