package com.idp.portal.config;

import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties(prefix = "portal")
public record PortalProperties(Keycloak keycloak, Aws aws) {

    public record Keycloak(String baseUrl, String realm, String clientId, String clientSecret,
                           String awsSsoUrlName, String adminRole) {

        public String realmUrl() {
            return baseUrl + "/realms/" + realm;
        }

        public String adminUrl() {
            return baseUrl + "/admin/realms/" + realm;
        }

        /** IdP-initiated SSO into AWS: Keycloak builds the SAML assertion and posts it to AWS. */
        public String awsLoginUrl() {
            return realmUrl() + "/protocol/saml/clients/" + awsSsoUrlName;
        }
    }

    public record Aws(String samlProviderName, String accountId, long roleCacheSeconds) {
    }
}
