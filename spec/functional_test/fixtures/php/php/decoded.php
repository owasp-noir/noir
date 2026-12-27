<?php
$data = \JSON_DECODE(json: \FILE_GET_CONTENTS(filename: 'php://input'));
echo $data?->status;
$unrelated = json_decode($raw);
$raw = file_get_contents('php://input');
$other = $service->json_decode($raw);
echo $other->ignored, $unrelated->alsoIgnored;
$record = \json_decode($raw, true);
echo $record['profile']['email'];
