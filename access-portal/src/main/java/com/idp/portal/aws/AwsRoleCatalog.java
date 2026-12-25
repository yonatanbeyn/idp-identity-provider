package com.idp.portal.aws;

import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Optional;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.idp.portal.config.PortalProperties;

import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.iam.IamClient;
import software.amazon.awssdk.services.iam.model.Role;
import software.amazon.awssdk.services.sts.StsClient;

/**
 * Lists the IAM roles users may request: every role whose trust policy lets the
 * portal realm's SAML provider call sts:AssumeRoleWithSAML. The admin only has to
 * create a role with that trust policy for it to appear in the dropdown.
 */
@Service
public class AwsRoleCatalog {

    private static final Logger log = LoggerFactory.getLogger(AwsRoleCatalog.class);

    private final PortalProperties.Aws props;
    private final ObjectMapper json;
    private final IamClient iam;

    private volatile String providerArn;
    private volatile List<AwsRole> cached = List.of();
    private volatile Instant cachedAt = Instant.EPOCH;

    public AwsRoleCatalog(PortalProperties props, ObjectMapper json) {
        this.props = props.aws();
        this.json = json;
        this.iam = IamClient.builder().region(Region.AWS_GLOBAL).build();
    }

    /** ARN of the IAM SAML provider, e.g. arn:aws:iam::123456789012:saml-provider/KeycloakPortalIDP. */
    public String providerArn() {
        if (providerArn == null) {
            String account = props.accountId();
            if (account == null || account.isBlank()) {
                try (StsClient sts = StsClient.builder().region(Region.US_EAST_1).build()) {
                    account = sts.getCallerIdentity().account();
                }
            }
            providerArn = "arn:aws:iam::" + account + ":saml-provider/" + props.samlProviderName();
        }
        return providerArn;
    }

    public synchronized List<AwsRole> requestableRoles() {
        if (Duration.between(cachedAt, Instant.now()).getSeconds() < props.roleCacheSeconds()) {
            return cached;
        }
        String provider = providerArn();
        List<AwsRole> roles = new ArrayList<>();
        for (Role role : iam.listRolesPaginator().roles()) {
            if (trustsProvider(role.assumeRolePolicyDocument(), provider)) {
                roles.add(new AwsRole(role.roleName(), role.arn(), role.description()));
            }
        }
        roles.sort(Comparator.comparing(AwsRole::name, String.CASE_INSENSITIVE_ORDER));
        cached = List.copyOf(roles);
        cachedAt = Instant.now();
        log.info("Found {} IAM roles trusting {}", roles.size(), provider);
        return cached;
    }

    public void refresh() {
        synchronized (this) {
            cachedAt = Instant.EPOCH;
        }
    }

    public Optional<AwsRole> find(String roleArn) {
        return requestableRoles().stream().filter(r -> r.arn().equals(roleArn)).findFirst();
    }

    /** IAM returns the trust policy URL-encoded. */
    boolean trustsProvider(String encodedPolicy, String provider) {
        if (encodedPolicy == null) {
            return false;
        }
        try {
            JsonNode doc = json.readTree(URLDecoder.decode(encodedPolicy, StandardCharsets.UTF_8));
            for (JsonNode stmt : asList(doc.path("Statement"))) {
                boolean allow = "Allow".equals(stmt.path("Effect").asText());
                boolean samlAction = asList(stmt.path("Action")).stream()
                    .anyMatch(a -> a.asText().equalsIgnoreCase("sts:AssumeRoleWithSAML"));
                boolean federated = asList(stmt.path("Principal").path("Federated")).stream()
                    .anyMatch(p -> p.asText().equals(provider));
                if (allow && samlAction && federated) {
                    return true;
                }
            }
        } catch (Exception e) {
            log.warn("Could not parse trust policy: {}", e.getMessage());
        }
        return false;
    }

    private static List<JsonNode> asList(JsonNode node) {
        List<JsonNode> out = new ArrayList<>();
        if (node.isArray()) {
            node.forEach(out::add);
        } else if (!node.isMissingNode() && !node.isNull()) {
            out.add(node);
        }
        return out;
    }
}
