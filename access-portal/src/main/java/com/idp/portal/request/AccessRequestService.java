package com.idp.portal.request;

import java.util.EnumSet;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.idp.portal.aws.AwsRole;
import com.idp.portal.aws.AwsRoleCatalog;
import com.idp.portal.keycloak.KeycloakAdminClient;

@Service
public class AccessRequestService {

    private static final Logger log = LoggerFactory.getLogger(AccessRequestService.class);

    private final AccessRequestRepository repo;
    private final AwsRoleCatalog catalog;
    private final KeycloakAdminClient keycloak;

    public AccessRequestService(AccessRequestRepository repo, AwsRoleCatalog catalog, KeycloakAdminClient keycloak) {
        this.repo = repo;
        this.catalog = catalog;
        this.keycloak = keycloak;
    }

    /** AWS expects each Role attribute value as "roleArn,providerArn". */
    private String samlRoleValue(String roleArn) {
        return roleArn + "," + catalog.providerArn();
    }

    public List<AccessRequest> requestsOf(String userId) {
        return repo.findByUserIdOrderByCreatedAtDesc(userId);
    }

    public List<AccessRequest> withStatus(RequestStatus status) {
        return repo.findByStatusOrderByCreatedAtAsc(status);
    }

    public List<AccessRequest> recentDecisions() {
        return repo.findTop50ByStatusInOrderByDecidedAtDesc(
            EnumSet.of(RequestStatus.REJECTED, RequestStatus.REVOKED, RequestStatus.CANCELLED));
    }

    @Transactional
    public AccessRequest submit(String userId, String username, String email, String roleArn, String justification) {
        AwsRole role = catalog.find(roleArn)
            .orElseThrow(() -> new IllegalArgumentException("That role is not available for request."));
        if (repo.existsByUserIdAndRoleArnAndStatusIn(userId, roleArn,
                EnumSet.of(RequestStatus.PENDING, RequestStatus.APPROVED))) {
            throw new IllegalStateException("You already have a pending or approved request for " + role.name() + ".");
        }
        AccessRequest saved = repo.save(new AccessRequest(userId, username, email, roleArn, role.name(), justification));
        log.info("Access request #{}: {} -> {}", saved.getId(), username, role.name());
        return saved;
    }

    @Transactional
    public void cancel(long id, String userId) {
        AccessRequest req = load(id);
        if (!req.getUserId().equals(userId)) {
            throw new IllegalArgumentException("Not your request.");
        }
        requireStatus(req, RequestStatus.PENDING);
        req.decide(RequestStatus.CANCELLED, req.getUsername(), "Cancelled by requester");
    }

    @Transactional
    public void approve(long id, String admin, String note) {
        AccessRequest req = load(id);
        requireStatus(req, RequestStatus.PENDING);
        if (catalog.find(req.getRoleArn()).isEmpty()) {
            throw new IllegalStateException("Role " + req.getRoleName()
                + " no longer exists or no longer trusts the portal SAML provider.");
        }
        keycloak.addAwsRole(req.getUserId(), samlRoleValue(req.getRoleArn()));
        req.decide(RequestStatus.APPROVED, admin, note);
        log.info("Request #{} approved by {}: {} -> {}", id, admin, req.getUsername(), req.getRoleName());
    }

    @Transactional
    public void reject(long id, String admin, String note) {
        AccessRequest req = load(id);
        requireStatus(req, RequestStatus.PENDING);
        req.decide(RequestStatus.REJECTED, admin, note);
        log.info("Request #{} rejected by {}", id, admin);
    }

    @Transactional
    public void revoke(long id, String admin, String note) {
        AccessRequest req = load(id);
        requireStatus(req, RequestStatus.APPROVED);
        keycloak.removeAwsRole(req.getUserId(), samlRoleValue(req.getRoleArn()));
        req.decide(RequestStatus.REVOKED, admin, note);
        log.info("Request #{} revoked by {}: {} -> {}", id, admin, req.getUsername(), req.getRoleName());
    }

    private AccessRequest load(long id) {
        return repo.findById(id).orElseThrow(() -> new IllegalArgumentException("Request #" + id + " not found."));
    }

    private static void requireStatus(AccessRequest req, RequestStatus expected) {
        if (req.getStatus() != expected) {
            throw new IllegalStateException("Request #" + req.getId() + " is " + req.getStatus()
                + ", expected " + expected + ".");
        }
    }
}
