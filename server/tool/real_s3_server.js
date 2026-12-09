const fs = require('fs');
const path = require('path');
const { createRequire } = require('module');
const requireLocal = createRequire(path.join(__dirname, '../.runtime/services/real-services/package.json'));
const S3rver = requireLocal('s3rver');

const directory = path.join(__dirname, '../.runtime/services/s3rver-data');
fs.mkdirSync(directory, { recursive: true });
const server = new S3rver({
  address: '127.0.0.1',
  port: 19000,
  directory,
  silent: false,
  vhostBuckets: false,
  allowMismatchedSignatures: false,
  configureBuckets: [{ name: 'archive7-real' }],
});
server.run((error) => {
  if (error) throw error;
  console.log('S3rver listening on 19000');
});
