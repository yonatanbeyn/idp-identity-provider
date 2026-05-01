# Stage 1: Build cassandra-kerberos authenticator JAR
FROM maven:3.9-eclipse-temurin-11 AS builder

RUN apt-get update && apt-get install -y git && rm -rf /var/lib/apt/lists/*

WORKDIR /build
RUN git clone https://github.com/instaclustr/cassandra-kerberos.git .
RUN mvn clean package -DskipTests -pl cassandra-4.1 -am

# Stage 2: Cassandra 4.1 with Kerberos authenticator
FROM cassandra:4.1.0

RUN apt-get update && apt-get install -y krb5-user && rm -rf /var/lib/apt/lists/*

# Copy the Kerberos authenticator JAR
COPY --from=builder /build/cassandra-4.1/target/cassandra-kerberos-*.jar /opt/cassandra/lib/

# Copy Kerberos config
COPY config/krb5.conf /etc/krb5.conf

# Copy JAAS config and Kerberos authenticator properties
COPY jaas/cassandra-jaas.conf /etc/cassandra/cassandra-jaas.conf
COPY config/cassandra-krb5.properties /etc/cassandra/cassandra-krb5.properties

# Add JVM Kerberos options to cassandra-env.sh
RUN echo '' >> /etc/cassandra/cassandra-env.sh && \
    echo '# Kerberos options' >> /etc/cassandra/cassandra-env.sh && \
    echo 'JVM_OPTS="$JVM_OPTS -Djava.security.auth.login.config=/etc/cassandra/cassandra-jaas.conf"' >> /etc/cassandra/cassandra-env.sh && \
    echo 'JVM_OPTS="$JVM_OPTS -Djava.security.krb5.conf=/etc/krb5.conf"' >> /etc/cassandra/cassandra-env.sh && \
    echo 'JVM_OPTS="$JVM_OPTS -Djavax.security.auth.useSubjectCredsOnly=false"' >> /etc/cassandra/cassandra-env.sh
