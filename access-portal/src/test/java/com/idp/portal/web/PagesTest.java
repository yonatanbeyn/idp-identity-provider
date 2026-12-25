package com.idp.portal.web;

import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.when;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.csrf;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.oidcLogin;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.redirectedUrl;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;
import static org.hamcrest.Matchers.containsString;
import static org.hamcrest.Matchers.not;

import java.util.List;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.test.autoconfigure.web.servlet.WebMvcTest;
import org.springframework.context.annotation.Import;
import org.springframework.security.core.authority.SimpleGrantedAuthority;
import org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.OidcLoginRequestPostProcessor;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;

import com.idp.portal.aws.AwsRole;
import com.idp.portal.aws.AwsRoleCatalog;
import com.idp.portal.config.PortalProperties;
import com.idp.portal.config.SecurityConfig;
import com.idp.portal.request.AccessRequest;
import com.idp.portal.request.AccessRequestService;
import com.idp.portal.request.RequestStatus;

@WebMvcTest({HomeController.class, AdminController.class})
@Import({SecurityConfig.class, TimeFormat.class})
@EnableConfigurationProperties(PortalProperties.class)
class PagesTest {

    @Autowired MockMvc mvc;
    @MockitoBean AccessRequestService requests;
    @MockitoBean AwsRoleCatalog catalog;

    private static final AwsRole RO = new AwsRole("PortalReadOnly", "arn:aws:iam::123456789012:role/PortalReadOnly", "Read-only");
    private static final AwsRole ADM = new AwsRole("PortalAdmin", "arn:aws:iam::123456789012:role/PortalAdmin", null);

    private static OidcLoginRequestPostProcessor user(String name, String... roles) {
        var login = oidcLogin().idToken(t -> t.subject("sub-" + name).claim("preferred_username", name));
        for (String r : roles) {
            login = login.authorities(new SimpleGrantedAuthority("ROLE_" + r));
        }
        return login;
    }

    @Test
    void homeShowsDropdownAndAwsButtonForApprovedRoles() throws Exception {
        AccessRequest approved = new AccessRequest("sub-carol", "carol", "c@x", RO.arn(), RO.name(), "need it");
        org.springframework.test.util.ReflectionTestUtils.setField(approved, "status", RequestStatus.APPROVED);
        when(requests.requestsOf("sub-carol")).thenReturn(List.of(approved));
        when(catalog.requestableRoles()).thenReturn(List.of(RO, ADM));

        mvc.perform(get("/").with(user("carol")))
            .andExpect(status().isOk())
            .andExpect(content().string(containsString("Sign in to the AWS Console")))
            .andExpect(content().string(containsString("http://kc.test/realms/aws-portal/protocol/saml/clients/amazon-aws")))
            // already-approved role is not offered again; the other one is
            .andExpect(content().string(containsString("<option value=\"" + ADM.arn() + "\"")))
            .andExpect(content().string(not(containsString("<option value=\"" + RO.arn() + "\""))))
            .andExpect(content().string(not(containsString(">Admin<"))));
    }

    @Test
    void homeWithoutApprovedRolesHidesAwsButton() throws Exception {
        when(requests.requestsOf(anyString())).thenReturn(List.of());
        when(catalog.requestableRoles()).thenReturn(List.of(RO));
        mvc.perform(get("/").with(user("dave")))
            .andExpect(status().isOk())
            .andExpect(content().string(not(containsString("Sign in to the AWS Console"))));
    }

    @Test
    void adminPageRequiresPortalAdmin() throws Exception {
        mvc.perform(get("/admin").with(user("dave"))).andExpect(status().isForbidden());
    }

    @Test
    void adminPageRendersPendingWithCsrfProtectedForms() throws Exception {
        AccessRequest pending = new AccessRequest("sub-dave", "dave", "d@x", RO.arn(), RO.name(), "debugging prod");
        when(requests.withStatus(RequestStatus.PENDING)).thenReturn(List.of(pending));
        when(requests.withStatus(RequestStatus.APPROVED)).thenReturn(List.of());
        when(requests.recentDecisions()).thenReturn(List.of());
        when(catalog.requestableRoles()).thenReturn(List.of(RO));
        when(catalog.providerArn()).thenReturn("arn:aws:iam::123456789012:saml-provider/KeycloakPortalIDP");

        mvc.perform(get("/admin").with(user("boss", "portal-admin")))
            .andExpect(status().isOk())
            .andExpect(content().string(containsString("debugging prod")))
            .andExpect(content().string(containsString("name=\"_csrf\"")))
            .andExpect(content().string(containsString("saml-provider/KeycloakPortalIDP")));
    }

    @Test
    void submitRequestRedirectsHome() throws Exception {
        mvc.perform(post("/requests").with(user("dave")).with(csrf())
                .param("roleArn", RO.arn()).param("justification", "need it"))
            .andExpect(status().is3xxRedirection())
            .andExpect(redirectedUrl("/"));
    }
}
