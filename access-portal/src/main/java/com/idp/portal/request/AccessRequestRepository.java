package com.idp.portal.request;

import java.util.Collection;
import java.util.List;

import org.springframework.data.jpa.repository.JpaRepository;

public interface AccessRequestRepository extends JpaRepository<AccessRequest, Long> {

    List<AccessRequest> findByUserIdOrderByCreatedAtDesc(String userId);

    List<AccessRequest> findByStatusOrderByCreatedAtAsc(RequestStatus status);

    List<AccessRequest> findTop50ByStatusInOrderByDecidedAtDesc(Collection<RequestStatus> statuses);

    boolean existsByUserIdAndRoleArnAndStatusIn(String userId, String roleArn, Collection<RequestStatus> statuses);
}
