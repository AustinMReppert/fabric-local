# Fabric Hadoop ABFS Auth Provider

## Build

Prerequisites:

- JDK 21
- Apache Maven
- Azure CLI 2.53.0 or later, authenticated with `az login` (the default credential), or another configured Azure
  Identity credential

From the project directory, run:

```sh
mvn clean package
```

The JAR is written to:

```text
target/fabric-hadoop-abfs-auth-provider-1.0.0.jar
```

To skip tests, run `mvn clean package -DskipTests`.

Hadoop and Commons Codec dependencies are declared with `provided` scope and must be available in the runtime
environment.

## Publishing to Maven Central

Release artifacts use the coordinates `io.github.austinmreppert:fabric-hadoop-abfs-auth-provider`.
Before publishing, create a GPG key, make its public key available through a public keyserver, and create a Maven Central
user token. Store that token outside this repository in `%USERPROFILE%/.m2/settings.xml`:

```xml
<settings>
  <servers>
    <server>
      <id>central</id>
      <username>YOUR_CENTRAL_TOKEN_USERNAME</username>
      <password>YOUR_CENTRAL_TOKEN_PASSWORD</password>
    </server>
  </servers>
</settings>
```

Run `mvn clean deploy` to build, sign, and upload a release bundle for validation. Publishing is manual: after the
bundle validates, publish it from the Maven Central Portal. Never reuse a released version.

## Authentication configuration

The provider supports the same credential methods as Azure Identity's
`DefaultAzureCredential`. Azure CLI is enabled by default; every other method is opt-in. When multiple credentials are
enabled, they are tried in the order shown below.

| Hadoop configuration                                       | Default | Credential                                                                             |
|------------------------------------------------------------|---------|----------------------------------------------------------------------------------------|
| `fs.azure.account.oauth2.azure.environment.enabled`        | `false` | Environment (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and a client secret or certificate) |
| `fs.azure.account.oauth2.azure.workload.identity.enabled`  | `false` | Azure workload identity                                                                |
| `fs.azure.account.oauth2.azure.managed.identity.enabled`   | `false` | Managed identity                                                                       |
| `fs.azure.account.oauth2.azure.intellij.enabled`           | `false` | IntelliJ IDEA Azure Toolkit account                                                    |
| `fs.azure.account.oauth2.azure.visual.studio.code.enabled` | `false` | Visual Studio Code Azure Resources account                                             |
| `fs.azure.account.oauth2.azure.cli.enabled`                | `true`  | Azure CLI (`az login`)                                                                 |
| `fs.azure.account.oauth2.azure.powershell.enabled`         | `false` | Azure PowerShell (`Connect-AzAccount`)                                                 |
| `fs.azure.account.oauth2.azure.developer.cli.enabled`      | `false` | Azure Developer CLI (`azd auth login`)                                                 |

Interactive browser authentication is not normally part of
`DefaultAzureCredential`; the SDK enables it there only when its optional broker integration is available. The provider
exposes it as a separate opt-in:

| Hadoop configuration                                        | Default | Credential                |
|-------------------------------------------------------------|---------|---------------------------|
| `fs.azure.account.oauth2.azure.interactive.browser.enabled` | `false` | Interactive browser login |

At least one credential must be enabled. These existing settings apply to all enabled credentials:

| Hadoop configuration                                       | Default                      | Purpose                                                                                  |
|------------------------------------------------------------|------------------------------|------------------------------------------------------------------------------------------|
| `fs.azure.account.oauth2.azure.cli.resource`               | `https://storage.azure.com/` | Token resource; converted to an Azure Identity `/.default` scope                         |
| `fs.azure.account.oauth2.azure.cli.tenant`                 | Current tool tenant          | Optional tenant ID                                                                       |
| `fs.azure.account.oauth2.azure.cli.timeout.seconds`        | `30`                         | Azure CLI and Azure Developer CLI process timeout; Azure PowerShell uses the SDK default |
| `fs.azure.account.oauth2.azure.managed.identity.client.id` | None                         | Optional user-assigned managed identity client ID                                        |

For example, to try managed identity first and Azure CLI second:

```text
fs.azure.account.oauth2.azure.managed.identity.enabled=true
fs.azure.account.oauth2.azure.cli.enabled=true
```
