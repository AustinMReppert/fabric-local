package com.fabric.auth;

import com.azure.core.credential.AccessToken;
import com.azure.core.credential.TokenCredential;
import com.azure.core.credential.TokenRequestContext;
import com.azure.identity.*;
import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.fs.azurebfs.extensions.CustomTokenProviderAdaptee;

import java.io.IOException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;

/**
 * Supplies ABFS OAuth tokens from enabled Azure Identity credentials.
 * Azure CLI is the only credential enabled by default.
 */
public final class FabricUserTokenProvider implements CustomTokenProviderAdaptee {
    public static final String AZ_RESOURCE = "fs.azure.account.oauth2.azure.cli.resource";
    public static final String AZ_TENANT = "fs.azure.account.oauth2.azure.cli.tenant";
    public static final String AZ_TIMEOUT_SECONDS = "fs.azure.account.oauth2.azure.cli.timeout.seconds";
    public static final String AZURE_CLI_ENABLED = "fs.azure.account.oauth2.azure.cli.enabled";
    public static final String AZURE_DEVELOPER_CLI_ENABLED = "fs.azure.account.oauth2.azure.developer.cli.enabled";
    public static final String AZURE_POWERSHELL_ENABLED = "fs.azure.account.oauth2.azure.powershell.enabled";
    public static final String ENVIRONMENT_ENABLED = "fs.azure.account.oauth2.azure.environment.enabled";
    public static final String WORKLOAD_IDENTITY_ENABLED = "fs.azure.account.oauth2.azure.workload.identity.enabled";
    public static final String MANAGED_IDENTITY_ENABLED = "fs.azure.account.oauth2.azure.managed.identity.enabled";
    public static final String MANAGED_IDENTITY_CLIENT_ID = "fs.azure.account.oauth2.azure.managed.identity.client.id";
    public static final String INTELLIJ_ENABLED = "fs.azure.account.oauth2.azure.intellij.enabled";
    public static final String VISUAL_STUDIO_CODE_ENABLED = "fs.azure.account.oauth2.azure.visual.studio.code.enabled";
    public static final String INTERACTIVE_BROWSER_ENABLED = "fs.azure.account.oauth2.azure.interactive.browser.enabled";

    private static final String DEFAULT_RESOURCE = "https://storage.azure.com/";
    private static final long DEFAULT_TIMEOUT_SECONDS = 30;
    private static final long REFRESH_MARGIN_MILLIS = Duration.ofMinutes(5).toMillis();

    private TokenCredential credential;
    private TokenRequestContext tokenRequest;
    private volatile Token token;

    @Override
    public synchronized void initialize(Configuration configuration, String accountName) throws IOException {
        String resource = configuration.getTrimmed(AZ_RESOURCE, DEFAULT_RESOURCE);
        String tenant = emptyToNull(configuration.getTrimmed(AZ_TENANT, ""));
        long timeoutSeconds = configuration.getLong(AZ_TIMEOUT_SECONDS, DEFAULT_TIMEOUT_SECONDS);
        if (timeoutSeconds <= 0) {
            throw new IOException(AZ_TIMEOUT_SECONDS + " must be greater than zero");
        }

        Duration timeout = Duration.ofSeconds(timeoutSeconds);
        List<TokenCredential> credentials = new ArrayList<>();
        if (configuration.getBoolean(ENVIRONMENT_ENABLED, false)) {
            credentials.add(new EnvironmentCredentialBuilder().build());
        }
        if (configuration.getBoolean(WORKLOAD_IDENTITY_ENABLED, false)) {
            credentials.add(new WorkloadIdentityCredentialBuilder().build());
        }
        if (configuration.getBoolean(MANAGED_IDENTITY_ENABLED, false)) {
            ManagedIdentityCredentialBuilder builder = new ManagedIdentityCredentialBuilder();
            String clientId = emptyToNull(configuration.getTrimmed(MANAGED_IDENTITY_CLIENT_ID, ""));
            if (clientId != null) {
                builder.clientId(clientId);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(INTELLIJ_ENABLED, false)) {
            IntelliJCredentialBuilder builder = new IntelliJCredentialBuilder();
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(VISUAL_STUDIO_CODE_ENABLED, false)) {
            VisualStudioCodeCredentialBuilder builder = new VisualStudioCodeCredentialBuilder();
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(AZURE_CLI_ENABLED, true)) {
            AzureCliCredentialBuilder builder = new AzureCliCredentialBuilder().processTimeout(timeout);
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(AZURE_POWERSHELL_ENABLED, false)) {
            AzurePowerShellCredentialBuilder builder = new AzurePowerShellCredentialBuilder();
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(AZURE_DEVELOPER_CLI_ENABLED, false)) {
            AzureDeveloperCliCredentialBuilder builder =
                    new AzureDeveloperCliCredentialBuilder().processTimeout(timeout);
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (configuration.getBoolean(INTERACTIVE_BROWSER_ENABLED, false)) {
            InteractiveBrowserCredentialBuilder builder = new InteractiveBrowserCredentialBuilder();
            if (tenant != null) {
                builder.tenantId(tenant);
            }
            credentials.add(builder.build());
        }
        if (credentials.isEmpty()) {
            throw new IOException("At least one Azure Identity credential must be enabled");
        }

        credential = credentials.size() == 1
                ? credentials.getFirst()
                : new ChainedTokenCredentialBuilder().addAll(credentials).build();
        tokenRequest = new TokenRequestContext().addScopes(toScope(resource));
        refreshToken();
    }

    @Override
    public String getAccessToken() throws IOException {
        Token current = token;
        if (current == null || current.expiresAtMillis - System.currentTimeMillis() <= REFRESH_MARGIN_MILLIS) {
            synchronized (this) {
                current = token;
                if (current == null
                        || current.expiresAtMillis - System.currentTimeMillis() <= REFRESH_MARGIN_MILLIS) {
                    refreshToken();
                    current = token;
                }
            }
        }
        return current.accessToken;
    }

    @Override
    public Date getExpiryTime() {
        Token current = token;
        return current == null ? new Date(0) : new Date(current.expiresAtMillis);
    }

    private void refreshToken() throws IOException {
        try {
            AccessToken accessToken = credential.getTokenSync(tokenRequest);
            if (accessToken == null || accessToken.getToken() == null || accessToken.getExpiresAt() == null) {
                throw new IOException("Azure Identity returned an incomplete access token");
            }
            token = new Token(accessToken.getToken(), accessToken.getExpiresAt().toInstant().toEpochMilli());
        } catch (RuntimeException e) {
            throw new IOException("Azure Identity could not obtain an access token", e);
        }
    }

    private static String toScope(String resource) {
        if (resource.endsWith("/.default")) {
            return resource;
        }
        return resource.endsWith("/") ? resource + ".default" : resource + "/.default";
    }

    private static String emptyToNull(String value) {
        return value == null || value.isEmpty() ? null : value;
    }

    private record Token(String accessToken, long expiresAtMillis) {
    }
}
