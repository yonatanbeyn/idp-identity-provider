package com.idp.portal.keycloak;

import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.UnaryOperator;

import org.springframework.core.ParameterizedTypeReference;
import org.springframework.http.MediaType;
import org.springframework.stereotype.Service;
import org.springframework.util.LinkedMultiValueMap;
import org.springframework.util.MultiValueMap;
import org.springframework.web.client.RestClient;

import com.idp.portal.config.PortalProperties;

/**
 * Minimal Keycloak Admin REST client. Authenticates as the portal client's service
 * account (client_credentials), which holds realm-management view-users and
 * manage-users. Its only job is editing the awsRoles user attribute that the AWS
 * SAML client's AWSRole mapper turns into https://aws.amazon.com/SAML/Attributes/Role.
 */
@Service
public class KeycloakAdminClient {

    public static final String AWS_ROLES_ATTRIBUTE = "awsRoles";

    private static final ParameterizedTypeReference<Map<String, Object>> MAP = new ParameterizedTypeReference<>() {};

    private final PortalProperties.Keycloak props;
    private final RestClient rest = RestClient.create();

    private String token;
    private Instant tokenExpiry = Instant.EPOCH;

    public KeycloakAdminClient(PortalProperties props) {
        this.props = props.keycloak();
    }

    private synchronized String token() {
        if (token != null && Instant.now().isBefore(tokenExpiry.minusSeconds(30))) {
            return token;
        }
        MultiValueMap<String, String> form = new LinkedMultiValueMap<>();
        form.add("grant_type", "client_credentials");
        form.add("client_id", props.clientId());
        form.add("client_secret", props.clientSecret());
        Map<String, Object> resp = rest.post()
            .uri(props.realmUrl() + "/protocol/openid-connect/token")
            .contentType(MediaType.APPLICATION_FORM_URLENCODED)
            .body(form)
            .retrieve()
            .body(MAP);
        token = (String) resp.get("access_token");
        tokenExpiry = Instant.now().plusSeconds(((Number) resp.get("expires_in")).longValue());
        return token;
    }

    public Map<String, Object> getUser(String userId) {
        return rest.get()
            .uri(props.adminUrl() + "/users/{id}", userId)
            .header("Authorization", "Bearer " + token())
            .retrieve()
            .body(MAP);
    }

    @SuppressWarnings("unchecked")
    public List<String> getAwsRoles(String userId) {
        Map<String, Object> attrs = (Map<String, Object>) getUser(userId).get("attributes");
        if (attrs == null || attrs.get(AWS_ROLES_ATTRIBUTE) == null) {
            return List.of();
        }
        return List.copyOf((List<String>) attrs.get(AWS_ROLES_ATTRIBUTE));
    }

    public void addAwsRole(String userId, String value) {
        updateAwsRoles(userId, roles -> {
            if (!roles.contains(value)) {
                roles.add(value);
            }
            return roles;
        });
    }

    public void removeAwsRole(String userId, String value) {
        updateAwsRoles(userId, roles -> {
            roles.remove(value);
            return roles;
        });
    }

    /**
     * Read-modify-write of the full user representation, so other attributes and
     * profile fields are preserved (a partial PUT would drop them).
     */
    @SuppressWarnings("unchecked")
    private synchronized void updateAwsRoles(String userId, UnaryOperator<List<String>> change) {
        Map<String, Object> user = getUser(userId);
        Map<String, Object> attrs = (Map<String, Object>) user.get("attributes");
        if (attrs == null) {
            attrs = new HashMap<>();
            user.put("attributes", attrs);
        }
        List<String> current = new ArrayList<>((List<String>) attrs.getOrDefault(AWS_ROLES_ATTRIBUTE, List.of()));
        attrs.put(AWS_ROLES_ATTRIBUTE, change.apply(current));
        rest.put()
            .uri(props.adminUrl() + "/users/{id}", userId)
            .header("Authorization", "Bearer " + token())
            .contentType(MediaType.APPLICATION_JSON)
            .body(user)
            .retrieve()
            .toBodilessEntity();
    }
}
