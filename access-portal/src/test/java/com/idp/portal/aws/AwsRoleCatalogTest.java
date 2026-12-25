package com.idp.portal.aws;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;

import org.junit.jupiter.api.Test;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.idp.portal.config.PortalProperties;

class AwsRoleCatalogTest {

    private static final String PROVIDER = "arn:aws:iam::123456789012:saml-provider/KeycloakPortalIDP";

    private final AwsRoleCatalog catalog = new AwsRoleCatalog(
        new PortalProperties(null, new PortalProperties.Aws("KeycloakPortalIDP", "123456789012", 60)),
        new ObjectMapper());

    private boolean trusts(String policy) {
        return catalog.trustsProvider(URLEncoder.encode(policy, StandardCharsets.UTF_8), PROVIDER);
    }

    @Test
    void acceptsRoleTrustingPortalProvider() {
        assertTrue(trusts("""
            {"Version":"2012-10-17","Statement":[{"Effect":"Allow",
             "Principal":{"Federated":"%s"},"Action":"sts:AssumeRoleWithSAML",
             "Condition":{"StringEquals":{"SAML:aud":"https://signin.aws.amazon.com/saml"}}}]}
            """.formatted(PROVIDER)));
    }

    @Test
    void acceptsArrayForms() {
        assertTrue(trusts("""
            {"Statement":{"Effect":"Allow","Principal":{"Federated":["arn:other","%s"]},
             "Action":["sts:TagSession","sts:AssumeRoleWithSAML"]}}
            """.formatted(PROVIDER)));
    }

    @Test
    void rejectsOtherProviderServiceRolesAndDeny() {
        assertFalse(trusts("""
            {"Statement":[{"Effect":"Allow","Principal":{"Federated":"arn:aws:iam::123456789012:saml-provider/KeycloakIDP"},
             "Action":"sts:AssumeRoleWithSAML"}]}"""));
        assertFalse(trusts("""
            {"Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}"""));
        assertFalse(trusts("""
            {"Statement":[{"Effect":"Deny","Principal":{"Federated":"%s"},"Action":"sts:AssumeRoleWithSAML"}]}
            """.formatted(PROVIDER)));
    }
}
