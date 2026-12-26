<?php
$route['default_controller'] = 'welcome';
$route['legacy/([a-z]+)/(\d+)']['get'] = 'legacy/show/$1/$2';
$route['legacy/(:num)/(:any)']['get'] = 'legacy/lookup/$1/$2';
$route['legacy/page(/:num)?']['get'] = 'legacy/page$1';
$route['legacy/year/(?<year>\d{4})']['get'] = 'legacy/year/$1';
