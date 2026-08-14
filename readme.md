``` bash
aws login
```


``` SQL - Amazon Athena
CREATE DATABASE cdc;


CREATE EXTERNAL TABLE cdc.cdc_public_movies
LOCATION 's3://project-cdc-delta-33939b682172a65314056c53ce/cdc/cdc_public_movies/'
TBLPROPERTIES ('table_type' = 'DELTA');



show columns in cdc_public_movies;


select count(distinct id) from cdc.cdc_public_movies;
```