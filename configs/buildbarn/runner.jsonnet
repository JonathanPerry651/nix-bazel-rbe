{
  buildDirectoryPath: '/bb-e2e/build',
  grpcServers: [{
    listenPaths: ['/bb-e2e/runner.sock'],
    authenticationPolicy: { allow: {} },
  }],
  setTmpdirEnvironmentVariable: true,
  nixStore: {
    storeDirectoryPath: '/nix/store',
    // Enforces per-action /nix/store isolation on Landlock-capable kernels
    // (GKE COS Milestone 133+); gracefully falls back on ENOSYS/EOPNOTSUPP.
    enforceLandlock: true,
  },
}
