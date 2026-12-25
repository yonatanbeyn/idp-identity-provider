package com.idp.portal.request;

import java.time.Instant;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.EnumType;
import jakarta.persistence.Enumerated;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Index;
import jakarta.persistence.Table;

@Entity
@Table(name = "access_request", indexes = {
    @Index(name = "idx_request_user", columnList = "userId"),
    @Index(name = "idx_request_status", columnList = "status")
})
public class AccessRequest {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;

    /** Keycloak user id (OIDC "sub"). */
    @Column(nullable = false)
    private String userId;

    @Column(nullable = false)
    private String username;

    private String email;

    @Column(nullable = false)
    private String roleArn;

    @Column(nullable = false)
    private String roleName;

    @Column(length = 1000)
    private String justification;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    private RequestStatus status = RequestStatus.PENDING;

    @Column(nullable = false)
    private Instant createdAt = Instant.now();

    private Instant decidedAt;
    private String decidedBy;

    @Column(length = 1000)
    private String decisionNote;

    protected AccessRequest() {
    }

    public AccessRequest(String userId, String username, String email,
                         String roleArn, String roleName, String justification) {
        this.userId = userId;
        this.username = username;
        this.email = email;
        this.roleArn = roleArn;
        this.roleName = roleName;
        this.justification = justification;
    }

    void decide(RequestStatus newStatus, String by, String note) {
        this.status = newStatus;
        this.decidedBy = by;
        this.decidedAt = Instant.now();
        this.decisionNote = note;
    }

    public Long getId() { return id; }
    public String getUserId() { return userId; }
    public String getUsername() { return username; }
    public String getEmail() { return email; }
    public String getRoleArn() { return roleArn; }
    public String getRoleName() { return roleName; }
    public String getJustification() { return justification; }
    public RequestStatus getStatus() { return status; }
    public Instant getCreatedAt() { return createdAt; }
    public Instant getDecidedAt() { return decidedAt; }
    public String getDecidedBy() { return decidedBy; }
    public String getDecisionNote() { return decisionNote; }
}
