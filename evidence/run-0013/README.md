# ArcBox ITPro Run 0013 — closeout

Sweden Central, E8s_v5, Windows Server 2025 Azure Edition, security type Standard. Provider Validate passed with partial nested coverage. One submission. ARM terminal: Failed. `monitoringResources` and `dataCollectionRules` succeeded at provider level; `clientVmDeployment` failed in Bootstrap.

The guest reported `artifacts/private-hash`. The expected pin matched the Run 0012 script. The bytes served at the Run 0013 release had changed after Dependency Agent request isolation. The hash of the VM's temporary download was not retained. The pin preflight rejected the original release and accepted the corrected offline copy. No weakening of guest integrity checks.

No nested guest, Arc, ingestion, Map or student acceptance is claimed. The Dashboard export shows the bound ARM failure and missing host samples. Access readback found no custom inbound allow rules, no out-of-group subnet attachment, no peering, no Arc guest and no visible group locks. The run did not open a temporary access rule. Raw logs and private inputs are not included.
