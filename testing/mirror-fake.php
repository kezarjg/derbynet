<?php
// Router script for a misbehaving "mirror" in test-mirror-sync.sh:
//   php -S 127.0.0.1:8773 testing/mirror-fake.php
// with MIRROR_FAKE_LOG naming a file to record requests in.
//
//   /redirect/...  302 to /capture/... (a redirect must not be followed)
//   /capture/...   records that it was reached, and whether the token came along
//   /slow/...      sleeps 5 s, then answers 503
//   /413/...       photo uploads (multipart) get nginx's 413 page; everything
//                  else is passed through to the real mirror at 127.0.0.1:8772

$uri = $_SERVER['REQUEST_URI'];
$log = getenv('MIRROR_FAKE_LOG');

function fake_log($line) {
  global $log;
  if ($log) {
    file_put_contents($log, $line."\n", FILE_APPEND);
  }
}

if (strpos($uri, '/redirect/') === 0) {
  header('Location: http://127.0.0.1:8773/capture/'.substr($uri, strlen('/redirect/')), true, 302);
  echo 'moved';
} else if (strpos($uri, '/capture/') === 0) {
  fake_log('capture reached; token header '
           .(isset($_SERVER['HTTP_X_DERBY_MIRROR_TOKEN']) ? 'PRESENT' : 'absent'));
  header('Content-Type: application/json');
  echo '{"voters":[],"votes":[],"instance":"captured"}';
} else if (strpos($uri, '/slow/') === 0) {
  sleep(5);
  http_response_code(503);
  echo 'slow';
} else if (strpos($uri, '/413/') === 0) {
  $type = isset($_SERVER['CONTENT_TYPE']) ? $_SERVER['CONTENT_TYPE'] : '';
  if (strpos($type, 'multipart/form-data') === 0) {
    fake_log('413 for a photo upload');
    http_response_code(413);
    echo "<html><head><title>413 Request Entity Too Large</title></head>"
        ."<body><center><h1>413 Request Entity Too Large</h1></center></body></html>\n";
    return true;
  }
  // Pass through to the real mirror
  $headers = 'X-Derby-Mirror-Token: '.(isset($_SERVER['HTTP_X_DERBY_MIRROR_TOKEN'])
                                       ? $_SERVER['HTTP_X_DERBY_MIRROR_TOKEN'] : '')."\r\n";
  if ($type !== '') {
    $headers .= "Content-Type: $type\r\n";
  }
  $context = stream_context_create(array('http' => array(
    'method' => $_SERVER['REQUEST_METHOD'],
    'header' => $headers,
    'content' => file_get_contents('php://input'),
    'ignore_errors' => true)));
  header('Content-Type: application/json');
  echo file_get_contents('http://127.0.0.1:8772/'.substr($uri, strlen('/413/')), false, $context);
} else {
  http_response_code(404);
  echo 'not found';
}
return true;
