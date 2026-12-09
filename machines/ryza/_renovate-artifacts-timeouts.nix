let
  vmSeconds = 15 * 60;
  proxyCaSeconds = 15;
  requestSeconds = 30;
  mkfsSeconds = 30;
  replySeconds = 15;
  errorSeconds = 5;
  # Allow for local disk I/O, reply validation and process/socket overhead.
  brokerHeadroomSeconds = 25;
  clientSeconds =
    vmSeconds
    + proxyCaSeconds
    + requestSeconds
    + mkfsSeconds
    + replySeconds
    + errorSeconds
    + brokerHeadroomSeconds;
  # Leave room for checkout, artifact installation and cleanup outside the wait.
  # Renovate's global executionTimeout is in whole minutes; round up.
  clientHeadroomSeconds = 3 * 60;
  executionTimeout = builtins.div (clientSeconds + clientHeadroomSeconds + 59) 60;
in
{
  inherit
    vmSeconds
    proxyCaSeconds
    requestSeconds
    mkfsSeconds
    replySeconds
    errorSeconds
    clientSeconds
    executionTimeout
    ;
}
