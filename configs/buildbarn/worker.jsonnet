local stateDir = std.extVar('BB_STATE_DIR');

{
  blobstore: {
    contentAddressableStorage: {
      grpc: { client: { address: '127.0.0.1:8980' } },
    },
    actionCache: {
      grpc: { client: { address: '127.0.0.1:8980' } },
    },
  },
  maximumMessageSizeBytes: 16 * 1024 * 1024,
  scheduler: { address: '127.0.0.1:8983' },
  outputUploadConcurrency: 8,
  inputDownloadConcurrency: 8,
  filePool: {
    blockDevice: {
      file: {
        path: stateDir + '/worker-filepool',
        sizeBytes: 16 * 1024 * 1024 * 1024,
      },
    },
  },
  buildDirectories: [{
    native: {
      buildDirectoryPath: '/bb-e2e/build',
      cacheDirectoryPath: '/bb-e2e/cache',
      maximumCacheFileCount: 100000,
      maximumCacheSizeBytes: 16 * 1024 * 1024 * 1024,
      cacheReplacementPolicy: 'LEAST_RECENTLY_USED',
    },
    runners: [{
      endpoint: { address: 'unix:///bb-e2e/runner.sock' },
      concurrency: 4,
      instanceNamePrefix: '',
      platform: {},
      maximumFilePoolFileCount: 100000,
      maximumFilePoolSizeBytes: 16 * 1024 * 1024 * 1024,
      workerId: { datacenter: 'wsl-gke-sim' },
    }],
  }],
}
