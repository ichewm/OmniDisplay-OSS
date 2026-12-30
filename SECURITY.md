# Security and privacy

Use devices you control on a trusted network. Screen contents and remote input are sensitive. Approve only a connection you just initiated. Device names are self-reported. The initial TLS certificate is trusted on first use, so the first connection requires a trusted environment.

- Approval allows viewing the virtual display and controlling the Mac pointer with touch and tablet events, including dragging, scrolling and right-clicking. The Mac rejects remote keyboard messages. Pointer actions can still interact with other applications.
- The pairing dialog grants device access. The Mac requests noninteractive Keychain access. If it cannot verify the saved credential, the device needs explicit approval again. Only approve a request you initiated. Choosing **Allow & Remember** replaces the previous credential after a successful save. Revoking a device removes its trust record immediately. Keychain cleanup runs separately and may be delayed or fail if access is denied.
- Wi-Fi control uses TLS. The receiver remembers the Mac certificate for the selected Bonjour service. The QUIC video connection must present a single-use ticket from the approved control connection.
- USB uses a local listener and a trusted USB connection through usbmuxd. The receiver checks a fresh proof against the saved certificate before sending pairing information. USB framing relies on the trusted local tunnel for confidentiality.
- Remembered pairing tokens use Keychain. A legacy token can remain in preferences until it is stored in Keychain. Unlock Keychain and retry pairing to resume migration. Removing or permanently denying a device clears its pending record. The Mac keeps its TLS key in its application support directory. Protect that directory and your backups.
- During a live session, the Mac keeps an in-memory digest of the verified pairing token. The second transport must present the same credential for the same paired device. Losing the last channel stops capture and input immediately. For up to 15 seconds after a streaming disconnect, a remembered device can resume with the session's in-memory handoff ID and the full credential matching that digest. The Mac checks that the trust record is still current and rotates the ID on resume. Revocation, service stop or another accepted session invalidates the handoff. A new receiver session has no ID and checks Keychain again. One-time grants cannot resume this way.
- Remove a device from the Mac panel to revoke its access. Forget a Mac from the receiver to remove its local pin and credential. Treat any unexpected identity change as a reason to stop and verify the Mac.
- Stop Service or Quit when finished. A force-kill can leave a virtual display until recovery.

## Local files

Mac logs live in `~/Library/Logs/OmniDisplay`. The main log rolls at 4 MB and keeps three numbered backups. Helper and pairing logs keep one backup each, rotating at 1 MB and 512 KB respectively. The receiver keeps its current 1 MB log and one backup in Documents. Long-running sessions rotate while running. Older timestamped Mac archives remain untouched. Review them locally and remove unneeded archives after quitting the app.

Names, addresses and device identifiers can appear in logs. New pairing audit entries include only the first eight characters of the device identifier. The certificate and private key are stored together in `~/Library/Application Support/OmniDisplay`. Keep both files private. A missing half of the identity prevents startup. Restore the matching pair from a trusted backup. Confirm certificate changes directly on the Mac before forgetting a stored identity.

## Reporting

Use **GitHub private vulnerability reporting** for OmniDisplay. Open [Security → Advisories](https://github.com/ichewm/OmniDisplay-OSS/security/advisories) in the upstream repository and choose **Report a vulnerability**. If that button is unavailable, keep the details private. You can open a public issue asking the maintainer to enable private reporting without describing the vulnerability.

Include the affected revision, OS versions, connection type, expected behavior, observed impact and minimal steps to reproduce using test data. Omit credentials, pairing tokens, private keys, raw logs, identifiers and screen content. Keep sensitive details out of public issues, pull requests and discussions.

### 私密报告安全问题

请在 [OmniDisplay-OSS 的安全公告页面](https://github.com/ichewm/OmniDisplay-OSS/security/advisories) 选择 **Report a vulnerability**。若入口不可用，可以公开请求维护者开启私密报告功能，请勿在公开内容中描述漏洞。

私密报告请注明受影响的版本、设备系统、连接方式、影响范围及使用测试数据的最小复现步骤。请移除配对凭据、密钥、原始日志、设备标识和屏幕内容。
