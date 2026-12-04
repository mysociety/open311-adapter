=head1 NAME

Open311::Endpoint::Integration::Ezytreev; - An integration with the Ezytreev backend

=head1 SYNOPSIS

=over 4

=item * Posts reports.

=item * Posts updates.

=item * Fetches updates.

=back

=head1 CONFIGURATION

Services are provided statically in the config under the C<category_mapping> key
with mappings from the Ezytreev C<EnquiryType> to C<name> and C<group> mappings.
Additionally, a mapping for fields to set in the C<UpdateEnquiry> call made when
creating the C<Enquiry> for the C<EnquiryType> can be given under C<create_field_overrides>.

C<forward_status_mapping> maps from FixMyStreet extended statuses to Ezytreev C<EnquiryStatusCode>.

C<reverse_status_mapping> maps from C<EnquiryStatusCode> to the corresponding FixMyStreet status.

C<statuses_to_show_notes_for> is a list of Ezytreev C<EnquiryType>s for which descriptions
will be pulled from the Ezytreev C<StatusInfo>.

=cut

package Open311::Endpoint::Integration::Ezytreev;

use JSON::MaybeXS;
use Digest::MD5 qw(md5_hex);
use DateTime::Format::W3CDTF;

use Integrations::Ezytreev;
use Open311::Endpoint::Service::UKCouncil::Ezytreev;
use Open311::Endpoint::Service::Request::Update::mySociety;

use Moo;
extends 'Open311::Endpoint';
with 'Open311::Endpoint::Role::mySociety';
with 'Role::EndpointConfig';
with 'Role::Logger';

has jurisdiction_id => (
    is => 'ro',
);

has ezytreev => (
    is => 'lazy',
    default => sub { Integrations::Ezytreev->new(config_filename => $_[0]->jurisdiction_id) }
);

sub get_integration {
    $_[0]->log_identifier($_[0]->jurisdiction_id);
    return $_[0]->ezytreev;
}

has category_mapping => (
    is => 'lazy',
    default => sub { $_[0]->endpoint_config->{category_mapping} }
);

has forward_status_mapping => (
    is => 'lazy',
    default => sub { $_[0]->endpoint_config->{forward_status_mapping} }
);

has reverse_status_mapping => (
    is => 'lazy',
    default => sub { $_[0]->endpoint_config->{reverse_status_mapping} }
);

has statuses_to_show_notes_for => (
    is => 'lazy',
    default => sub {
        return { map { $_ => 1 } @{$_[0]->endpoint_config->{statuses_to_show_notes_for}} };
    }
);

sub services {
    my $self = shift;
    my $services = $self->category_mapping;
    my @services = map {
        my $name = $services->{$_}{name};
        my $service = Open311::Endpoint::Service::UKCouncil::Ezytreev->new(
            service_name => $name,
            service_code => $_,
            description => $name,
            $services->{$_}{group} ? (group => $services->{$_}{group}) : (),
      );
    } sort keys %$services;
    return @services;
}

sub process_service_request_args {
    my ($self, $crm_xref, $service, $args) = @_;

    my $payload = {
        CRMXRef => $crm_xref,
        EnquiryDescription => $args->{description},
        Forename => $args->{first_name},
        Surname => substr($args->{last_name}, 0, 20),
        Category => "T",  # Always T, the actual category goes into EnquiryType below
        EnquiryType => $args->{service_code},
        TelHome => $args->{phone},
        EmailAddress => $args->{email},
        EnquiryOX => $args->{attributes}->{easting},
        EnquiryOY => $args->{attributes}->{northing},
        TreeCodes => $args->{attributes}->{tree_code},
    };

    my $service_code = $args->{service_code};
    my $service_config = $self->category_mapping->{$service_code};
    my $create_field_overrides = $service_config->{create_field_overrides};
    foreach my $field (keys %$create_field_overrides) {
        $payload->{$field} = $create_field_overrides->{$field};
    }

    return $payload;
}

sub post_service_request {
    my ($self, $service, $args) = @_;
    die "No such service" unless $service;

    my $crm_xref = "fms:" . $args->{attributes}->{fixmystreet_id};
    my $payload = $self->process_service_request_args($crm_xref, $service, $args);
    my $response = $self->ezytreev->update_enquiry($payload);

    if (!$response->is_success) {
        my $msg = decode_json($response->content);
        my $error = "Failed to send report to ezytreev: $msg->{status} $msg->{title}";
        foreach (keys %{$msg->{errors}}) {
            $error .= " $_:" . join(' / ', @{$msg->{errors}{$_}});
        }
        die $error;
    }

    # Enquiry ID is the body of the response
    my $enquiry_id = $response->content;
    $enquiry_id =~ s/^\s+|\s+$//g;

    # Now deal with photos.
    foreach my $media_url (@{$args->{media_url}}) {
        my $response = $self->ezytreev->upload_enquiry_document({
            crm_xref => $crm_xref,
            media_url => $media_url,
        });

        if (!$response->is_success) {
            $self->logger->warn("Error sending photo: $media_url");
            next;
        }
    }

    return $self->new_request(
        service_request_id => "ezytreev-" . $enquiry_id,
    );
}

sub get_service_request_updates {
    my ($self, $args) = @_;

    my $start = DateTime::Format::W3CDTF->parse_datetime($args->{start_date});
    my $end = DateTime::Format::W3CDTF->parse_datetime($args->{end_date});

    my $response = $self->ezytreev->get_enquiry_changes($start, $end);
    die "Failed to get report updates from ezytreev" unless $response->is_success;

    my @updates;
    my $enquiry_changes = decode_json($response->content);
    my $w3c = DateTime::Format::W3CDTF->new;

    foreach my $enquiry (@$enquiry_changes) {
        # Ignore updates on enquiries that weren't created by FMS
        next unless substr($enquiry->{CRMXRef}, 0, 4) eq 'fms:';
        foreach my $enquiry_status (@{$enquiry->{StatusHistory}}) {
            # Ignore updates created by FMS
            next if ($enquiry_status->{StatusByName} || '') eq 'CRM System';

            # Ignore updates that relate to creating/attaching order items as
            # these result in duplicate status updates appearing for the same
            # status code.
            next if $enquiry_status->{StatusInfo} =~ m#^Enquiry created/attached to order item \d+#;

            my $status_code = $enquiry_status->{EnquiryStatusCode};
            my $status = $self->reverse_status_mapping->{$status_code};
            if (!$status) {
                $self->logger->warn("Missing reverse status mapping for EnquiryStatusCode: " .
                    "'$status_code'; Enquiry ref: $enquiry->{EnqRef}; EnquiryStatusID: $enquiry_status->{EnquiryStatusID}; ignoring\n");
                next;
            }
            my $dt = $w3c->parse_datetime($enquiry_status->{StatusDate});

            # Default to blank description so automated response template can be used in FMS.
            my $description = "";
            if ($self->statuses_to_show_notes_for->{$status_code}) {
                $description = $enquiry_status->{StatusInfo} || '';
            }

            my %update_args = (
                status => $status,
                update_id => "ezytreev-update-" . $enquiry_status->{EnquiryStatusID},
                service_request_id => "ezytreev-" . $enquiry->{EnqRef},
                description => $description,
                updated_datetime => $dt,
                external_status_code => $status_code,
            );
            push @updates, Open311::Endpoint::Service::Request::Update::mySociety->new(%update_args);
        }
    }
    return @updates;
}

sub post_service_request_update {
    my ($self, $args) = @_;

    my $crm_xref = "fms:" . $args->{service_request_id_ext};

    my $body = {
        CRMXRef => $crm_xref,
        StatusInfo => $args->{description},
    };

    my $status_code = $self->forward_status_mapping->{$args->{status}};

    if ($status_code) {
        $body->{EnquiryStatusCode} = $status_code;
    } else {
        $self->logger->warn("Missing forward status mapping for $args->{status} " .
            "(service_request_id_ext: $args->{service_request_id_ext})\n");
    }

    my $response = $self->ezytreev->update_enquiry($body);

    die "Failed to send update to ezytreev" unless $response->is_success;

    # Now deal with photos.
    foreach my $media_url (@{$args->{media_url}}) {
        my $response = $self->ezytreev->upload_enquiry_document({
            crm_xref => $crm_xref,
            media_url => $media_url,
        });

        if (!$response->is_success) {
            $self->logger->warn("Error sending photo: $media_url");
            next;
        }
    }

    # Enquiry ID is the body of the response
    my $enquiry_id = $response->content;
    $enquiry_id =~ s/^\s+|\s+$//g;
    return Open311::Endpoint::Service::Request::Update::mySociety->new(
        service_request_id => "ezytreev-" . $enquiry_id,
        status => lc $args->{status},
        update_id => $args->{update_id},
    );
}

__PACKAGE__->run_if_script;
