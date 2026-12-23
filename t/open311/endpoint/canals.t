package Integrations::Rest::Dummy;
use Path::Tiny;
use Moo;
use Test::More;
use Test::MockModule;
use JSON::MaybeXS qw(encode_json decode_json);

extends 'Integrations::Rest';

# The bodies most recently POSTed, for subtests to assert against.
my ($posted_incident, $posted_case);
# The most recent incident search, for subtests to check its filter.
my $incident_search_uri;
# Pages of incident search results keyed by offset, for subtests to set.
my $incident_pages;
# The token Sugar hands out on login, for subtests to change.
my $access_token = 'OpenSesame';
# The contact ids Sugar's match returns as duplicates, for subtests to set.
my @duplicate_contacts;
# The contacts created and flagged for merging, for subtests to check.
my (@created_contacts, %flagged_contacts);
# A contact id whose flagging fails, for subtests to set.
my $unflaggable_contact = '';

my $lwp = Test::MockModule->new('LWP::UserAgent');

$lwp->mock(request => sub {
    my ($ua, $req) = @_;
    if (($req->header('Authorization') // '') eq 'Bearer Expired') {
        return HTTP::Response->new(401, 'Unauthorized', [], encode_json({
            error => 'invalid_grant',
            error_message => 'The access token provided is invalid.',
        }));
    } elsif ($req->uri =~ /Token/) {
        like $req->uri, qr/example\.com\/api\//, 'api url read from config';
        return HTTP::Response->new(200, 'OK', [], encode_json({ 'access_token' => $access_token }));
    } elsif ($req->uri =~ /Incidents$/) {
        $posted_incident = decode_json($req->content);
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        return HTTP::Response->new(200, 'OK', [], encode_json({
            id => 'incident-12345',
            crt_incidents_number => 67890,
        }));
    } elsif ($req->uri =~ /Incidents\?filter/) {
        $incident_search_uri = URI->new($req->uri);
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        if ($incident_pages) {
            my %query = $incident_search_uri->query_form;
            return HTTP::Response->new(200, 'OK', [], encode_json($incident_pages->{ $query{offset} }));
        }
        return HTTP::Response->new(200, 'OK', [], path(__FILE__)->sibling("/json/sugar/canals_incident.json")->slurp);
    } elsif ($req->uri =~ /Contacts\/match$/) {
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        return HTTP::Response->new(400, 'Bad Request', [], encode_json({
            error => 'unknown_exception',
            error_message => 'Multiple contacts found with supplied email address and name',
            contacts => [ @duplicate_contacts ],
        })) if @duplicate_contacts;
        return HTTP::Response->new(200, 'OK', [], encode_json({ 'id' => 'user-236' }));
    } elsif ($req->method eq 'POST' && $req->uri =~ /Contacts$/) {
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        push @created_contacts, decode_json($req->content);
        return HTTP::Response->new(200, 'OK', [], path(__FILE__)->sibling("/json/sugar/canals_contact.json")->slurp);
    } elsif ($req->method eq 'PUT' && $req->uri =~ /Contacts\/([^\/]+)$/) {
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        return HTTP::Response->new(500, 'Internal Server Error', [], encode_json({
            error => 'unknown_exception',
            error_message => 'Something went wrong',
        })) if $1 eq $unflaggable_contact;
        $flagged_contacts{$1} = decode_json($req->content);
        return HTTP::Response->new(200, 'OK', [], encode_json({ 'id' => $1 }));
    } elsif ($req->uri =~ /Incidents\/incident-12345\/incidents_case/) {
        $posted_case = decode_json($req->content);
        is $req->header('Authorization'),'Bearer OpenSesame', 'Authorisation header set';
        return HTTP::Response->new(200, 'OK', [], encode_json({ 'related_record' => { 'id' => 'case-3456' } }));
    }
});

sub _build_config_file { path(__FILE__)->sibling("canals.yml")->stringify };

package Open311::Endpoint::Integration::Sugar::Dummy;
use Path::Tiny;
use Moo;
use HTTP::Response;
use HTTP::Headers;

extends 'Open311::Endpoint::Integration::Sugar';

has integration_class => (
    is => 'ro',
    default => 'Integrations::Rest::Dummy',
);

package main;

use strict; use warnings;

use utf8;

use Test::More;
use Test::MockTime ':all';
use Path::Tiny;
use Open311::Endpoint::Service::UKCouncil;
use JSON::MaybeXS qw(encode_json decode_json);

BEGIN { $ENV{TEST_MODE} = 1; }

my $canals_endpoint = Open311::Endpoint::Integration::Sugar::Dummy->new(
    jurisdiction_id => 'canals_sugar',
    config_file => path(__FILE__)->sibling("canals.yml")->stringify,
    );

subtest "GET Service List" => sub {
    my $res = $canals_endpoint->run_test_request( GET => '/services.xml' );
    ok $res->is_success, 'xml success';
    is $res->content, '<?xml version="1.0" encoding="utf-8"?>
<services>
  <service>
    <description>Access issues</description>
    <group>Aqueduct</group>
    <keywords></keywords>
    <metadata>true</metadata>
    <service_code>AccessIssues</service_code>
    <service_name>Access issues (CRT: Aqueduct)</service_name>
    <type>realtime</type>
  </service>
  <service>
    <description>Fallen trees</description>
    <group>Blocked towpath</group>
    <keywords></keywords>
    <metadata>true</metadata>
    <service_code>FallenTrees</service_code>
    <service_name>Fallen trees (CRT: Blocked towpath)</service_name>
    <type>realtime</type>
  </service>
</services>
', 'Categories fetched';
};

subtest "Check user login" => sub {
    my $res = $canals_endpoint->_do_login('Test', 'User', 'test@example.com');
    ok $canals_endpoint->access_token, 'OpenSesame';
};

subtest "Headers use the access token from the latest login" => sub {
    my $endpoint = Open311::Endpoint::Integration::Sugar::Dummy->new(
        jurisdiction_id => 'canals_sugar',
        config_file => path(__FILE__)->sibling("canals.yml")->stringify,
    );
    $endpoint->_do_login;
    is $endpoint->headers->{Authorization}, 'Bearer OpenSesame', 'First token used';

    $access_token = 'NewSesame';
    $endpoint->_do_login;
    is $endpoint->headers->{Authorization}, 'Bearer NewSesame', 'Token from the new login used';
    $access_token = 'OpenSesame';
};

sub post_report {
    my %overrides = @_;
    my %params = (
        jurisdiction_id => 'canals',
        api_key => 'api-key',
        media_url => [],
        service_code => 'AccessIssues',
        address_string => '22 Acacia Avenue',
        first_name => 'Bob',
        last_name => 'Mould',
        email => 'test@example.com',
        description => 'Aqueduct is blocked by tree',
        lat => '50',
        long => '0.1',
        'attribute[description]' => 'Aqueduct is blocked by tree',
        'attribute[title]' => 'Aqueduct by Potters Bridge is blocked',
        'attribute[report_url]' => 'http://localhost/1',
        'attribute[easting]' => 1,
        'attribute[northing]' => 2,
        'attribute[category]' => 'Access Issues (CRT: Aqueduct)',
        'attribute[fixmystreet_id]' => 1,
        'attribute[location_description]' => '12',
        'attribute[region_c]' => 'Wales & South West',
        'attribute[Q1]' => 'Yes',
        %overrides,
    );
    return $canals_endpoint->run_test_request( POST => '/requests.json', %params );
}

subtest "POST report" => sub {
    set_fixed_time('2026-07-29T12:00:00Z');

    my $res = post_report();
    is $res->code, 200, 'Report submitted ok';
    is_deeply decode_json($res->content), [ { service_request_id => '67890' } ], 'Incident number returned to FMS';
    is_deeply $posted_incident, {
      'longitude' => '0.1',
      'fms_category' => 'aqueduct',
      'type' => 'Administration',
      'status' => 'open',
      'location_description' => '12',
      'region_c' => 'wales_south_west',
      'original_fms_id' => '1',
      'description' => 'Aqueduct is blocked by tree

This is the question: Yes',
      'name' => 'Aqueduct by Potters Bridge is blocked',
      'fms_subcategory' => 'access_issues',
      'priority' => '',
      'resolution' => 'Accepted',
      'media_url' => '',
      'fms_public_url' => 'http://localhost/1',
      'latitude' => '50',
      'latest_fms_id' => '1',
      'publish_on_fms_c' => '1',
      'sync_status' => 'synced',
      'last_sync_date' => '2026-07-29',
    }, 'Incident posted to Sugar, with the region mapped to its dropdown value';
    is_deeply $posted_case, {
      'type' => 'General Query',
      'source' => 'FixMyStreet',
      'priority' => '',
      'name' => 'Aqueduct by Potters Bridge is blocked',
      'description' => 'Aqueduct is blocked by tree',
      'primary_contact_id' => 'user-236',
      'crt_location_description_c' => '12',
      'crt_fms_category_c' => 'aqueduct',
      'crt_fms_subcategory_c' => 'access_issues',
      'latitude_c' => '50',
      'longitude_c' => '0.1',
      'region_c' => 'wales_south_west',
    }, 'Case posted to Sugar';
    restore_time();
};

subtest "POST report with a region that isn't in the mapping" => sub {
    my $res = post_report('attribute[region_c]' => 'Atlantis');
    is $res->code, 200, 'Report submitted ok';
    is $posted_incident->{region_c}, '', 'Unmapped region sent as blank';
    is $posted_case->{region_c}, '', 'Unmapped case region sent as blank';
};

subtest "POST report without a region" => sub {
    my $res = post_report('attribute[region_c]' => '');
    is $res->code, 200, 'Report submitted ok';
    is $posted_incident->{region_c}, '', 'Missing incident region sent as blank';
    is $posted_case->{region_c}, '', 'Missing case region sent as blank';
};

subtest "POST report from a user with duplicate contacts" => sub {
    @duplicate_contacts = ('738b2c0c-51d0-11f0-bf51-a0d3c106b134', 'dfe725c2-63e5-11f1-a2fb-a0d3c106b134');

    my $res = post_report();
    is $res->code, 200, 'Report submitted ok';
    is_deeply \@created_contacts, [ {
        first_name => 'Bob',
        last_name => 'Mould',
        email1 => 'test@example.com',
    } ], 'New contact created with the details used for matching';
    is $posted_case->{primary_contact_id}, '4c1e9a2e-c62c-11f1-9656-a0d3c106b134', 'Case uses the new contact';
    is_deeply [ sort keys %flagged_contacts ], [
        '4c1e9a2e-c62c-11f1-9656-a0d3c106b134',
        '738b2c0c-51d0-11f0-bf51-a0d3c106b134',
        'dfe725c2-63e5-11f1-a2fb-a0d3c106b134',
    ], 'Duplicates and new contact flagged';
    ok $flagged_contacts{'4c1e9a2e-c62c-11f1-9656-a0d3c106b134'}{needs_review_c}, 'Flagged as needing review';
    is $flagged_contacts{'4c1e9a2e-c62c-11f1-9656-a0d3c106b134'}{con_needs_review_reason_c}, 'Merge', 'Review reason is a merge';

    @duplicate_contacts = ();
    @created_contacts = ();
    %flagged_contacts = ();
};

subtest "POST report still succeeds if flagging a duplicate contact fails" => sub {
    @duplicate_contacts = ('738b2c0c-51d0-11f0-bf51-a0d3c106b134', 'dfe725c2-63e5-11f1-a2fb-a0d3c106b134');
    $unflaggable_contact = '738b2c0c-51d0-11f0-bf51-a0d3c106b134';

    my $res = post_report();
    is $res->code, 200, 'Report submitted ok';
    is $posted_case->{primary_contact_id}, '4c1e9a2e-c62c-11f1-9656-a0d3c106b134', 'Case uses the new contact';
    is_deeply [ sort keys %flagged_contacts ], [
        '4c1e9a2e-c62c-11f1-9656-a0d3c106b134',
        'dfe725c2-63e5-11f1-a2fb-a0d3c106b134',
    ], 'Other contacts still flagged';

    @duplicate_contacts = ();
    @created_contacts = ();
    %flagged_contacts = ();
    $unflaggable_contact = '';
};

subtest "Look up services using Sugar category and subcategory values" => sub {
    my $endpoint = Open311::Endpoint::Integration::Sugar::Dummy->new(
        jurisdiction_id => 'canals_sugar',
        config_file => path(__FILE__)->sibling("canals.yml")->stringify,
        service_list => {
            AqueductOther => { name => 'Other', group => 'Aqueduct' },
            BridgeOther => { name => 'Other', group => 'Bridge' },
            AqueductGraffiti => { name => 'Graffiti', group => 'Aqueduct' },
        },
        category_mapping => {
            Aqueduct => 'aquaduct',
            Bridge => 'bridge',
            Other => 'other',
            Graffiti => 'graffiti',
        },
    );

    is $endpoint->_lookup_service_code('aquaduct', 'other'), 'AqueductOther',
        'Sugar enum values resolve to the configured service';
    is $endpoint->_lookup_service_code('bridge', 'other'), 'BridgeOther',
        'The same subcategory in another group resolves to its own service';
    is $endpoint->_lookup_service_code('aquaduct', 'graffiti'), 'AqueductGraffiti',
        'Another subcategory in the same group resolves to its own service';
};

subtest "GET report" => sub {
    my $res = $canals_endpoint->run_test_request
      (
       GET => 'requests.json?jurisdiction_id=dummy&start_date=2019-01-02T00:00:00Z&end_date=2019-01-01T02:00:00Z',
      );
    is $res->code, 200, 'Report created for FMS';
    is_deeply decode_json($res->content), [
                                           {
                                            "zipcode" => "",
                                            "status" => "open",
                                            "service_code" => "FallenTrees",
                                            "address_id" => "",
                                            "service_request_id" => "67890",
                                            "lat" => 10,
                                            "address" => "",
                                            "updated_datetime" => "2026-08-03T14:28:45+01:00",
                                            "long" => -1,
                                            "title" => "Towpath blocked",
                                            "description" => "Tree fallen over towpath",
                                            "media_url" => "",
                                            "service_name" => "Fallen trees (CRT: Blocked towpath)",
                                            "requested_datetime" =>"2026-07-31T15:28:45+01:00"
                                           }
                                          ], 'Incident number returned, incident with unmapped status skipped';
};

subtest "GET reports skips incidents that don't match a service" => sub {
    my $sugar = Test::MockModule->new('Open311::Endpoint::Integration::Sugar');
    my %incident = (
        status => 'open',
        date_entered => '2026-07-31T15:28:45+01:00',
        date_modified => '2026-08-03T14:28:45+01:00',
        latitude => 10,
        longitude => -1,
    );
    $sugar->mock(_get_modified_incidents => sub { { records => [
        { %incident, id => 'no-category', fms_category => '', fms_subcategory => '' },
        { %incident, id => 'no-subcategory', fms_category => 'towpath', fms_subcategory => '' },
        { %incident, id => 'matched', crt_incidents_number => 123, fms_category => 'towpath', fms_subcategory => 'fallen_tree' },
    ] } });

    my $res = $canals_endpoint->run_test_request(
        GET => 'requests.json?jurisdiction_id=dummy&start_date=2019-01-02T00:00:00Z&end_date=2019-01-01T02:00:00Z',
    );
    is $res->code, 200, 'Reports fetched for FMS';
    is_deeply [ map { $_->{service_request_id} } @{ decode_json($res->content) } ], [ '123' ],
        'Incidents without a matching service skipped';
};

subtest "GET reports with statuses beyond open and closed" => sub {
    my $sugar = Test::MockModule->new('Open311::Endpoint::Integration::Sugar');
    my $number = 100;
    $sugar->mock(_get_modified_incidents => sub { { records => [
        map { {
            id => $_,
            crt_incidents_number => ++$number,
            status => $_,
            fms_category => 'towpath',
            fms_subcategory => 'fallen_tree',
            date_entered => '2026-07-31T15:28:45+01:00',
            date_modified => '2026-08-03T14:28:45+01:00',
            latitude => 10,
            longitude => -1,
        } } qw(in_progress under_review resolved)
    ] } });

    my $res = $canals_endpoint->run_test_request(
        GET => 'requests.json?jurisdiction_id=dummy&start_date=2019-01-02T00:00:00Z&end_date=2019-01-01T02:00:00Z',
    );
    is $res->code, 200, 'Reports fetched for FMS';
    is_deeply { map { $_->{service_request_id} => $_->{status} } @{ decode_json($res->content) } },
        { 101 => 'in_progress', 102 => 'investigating', 103 => 'fixed' },
        'Sugar statuses mapped to extended Open311 statuses';
};

subtest "GET report updates" => sub {

    my $res = $canals_endpoint->run_test_request
      (
       GET => 'servicerequestupdates.json?jurisdiction_id=dummy&start_date=2026-08-03T13:00:00Z&end_date=2026-08-03T15:00:00Z',
      );
    is $res->code, 200, 'Updates fetched for FMS';
    is_deeply [ $incident_search_uri->query_form ], [
        'filter[0][modified_user_id][$not_equals]' => 'crm-user-id-example',
        'filter[1][date_modified][$gte]' => '2026-08-03T13:00:00Z',
        'filter[2][date_modified][$lte]' => '2026-08-03T15:00:00Z',
        'filter[3][publish_on_fms_c][$equals]' => '1',
        'max_num' => 100,
        'offset' => 0,
    ], 'Incidents filtered on date modified in UTC, excluding FMS edits';
    is_deeply decode_json($res->content), [
          {
            'external_status_code' => 'open',
            'status' => 'open',
            'update_id' => '2026-08-03T142845',
            'updated_datetime' => '2026-08-03T14:28:45+01:00',
            'description' => 'Tree has been cleared from the towpath',
            'media_url' => '',
            'extras' => { 'latest_data_only' => 1 },
            'service_request_id' => '67890'
          }
        ], 'Update fetched, incident with unmapped status skipped';
};

subtest "GET report updates across several pages" => sub {
    my $incident = sub { {
        id => "incident-$_[0]",
        crt_incidents_number => $_[0],
        status => 'open',
        date_modified => '2026-08-03T14:28:45+01:00',
    } };
    $incident_pages = {
        0 => { next_offset => 2, records => [ $incident->(101), $incident->(102) ] },
        2 => { next_offset => -1, records => [ $incident->(103) ] },
    };

    my $res = $canals_endpoint->run_test_request(
        GET => 'servicerequestupdates.json?jurisdiction_id=dummy&start_date=2026-08-03T13:00:00Z&end_date=2026-08-03T15:00:00Z',
    );
    is $res->code, 200, 'Updates fetched for FMS';
    is_deeply [ map { $_->{service_request_id} } @{ decode_json($res->content) } ], [ '101', '102', '103' ],
        'Incidents from every page fetched';

    $incident_pages = undef;
};

subtest "Sugar's error details returned when a call fails" => sub {
    $access_token = 'Expired';
    my $res = $canals_endpoint->run_test_request(
        GET => 'servicerequestupdates.json?jurisdiction_id=dummy&start_date=2026-08-03T13:00:00Z&end_date=2026-08-03T15:00:00Z',
    );
    is $res->code, 500, 'Fetch failed';
    like $res->content, qr/Sugar call failed: \[invalid_grant\] The access token provided is invalid\./,
        'Error and message from Sugar included';

    $access_token = 'OpenSesame';
};

done_testing;
